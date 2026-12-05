#!/usr/bin/env python3
"""Fence and export an installed Compose workspace for a same-schema candidate."""
import argparse
import ctypes
from contextlib import ExitStack
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def sync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def digest(path):
    require(not path.is_symlink() and path.is_file(), f"Missing regular file {path}")
    with path.open("rb") as stream:
        result = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
        return result.hexdigest()


def save(path, state, phase):
    state["phase"] = phase
    partial = path.with_name("state.partial")
    partial.unlink(missing_ok=True)
    with os.fdopen(os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as output:
        output.write((json.dumps(state, indent=2, sort_keys=True) + "\n").encode())
        output.flush()
        os.fsync(output.fileno())
    os.replace(partial, path)
    sync_dir(path.parent)


def exchange_environment(env, held):
    # Both Darwin and Linux define flag 2 as the atomic exchange of two
    # names. Even a killed operator leaves a file or a directory at .env.
    libc = ctypes.CDLL(None, use_errno=True)
    exchange = getattr(libc, "renameatx_np" if sys.platform == "darwin" else "renameat2", None)
    require(exchange, "This filesystem needs atomic file and directory exchange.")
    with ExitStack() as files:
        descriptors = []
        for folder in (env.parent, held.parent):
            fd = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            files.callback(os.close, fd)
            descriptors.append(fd)
        if exchange(descriptors[0], os.fsencode(env.name), descriptors[1], os.fsencode(held.name), 2):
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        for fd in descriptors:
            os.fsync(fd)


def park_environment(env, held):
    held.mkdir(mode=0o700)
    exchange_environment(env, held)


def check_environment(env, held, state):
    require(digest(held) == state["env_sha256"], "Saved beta environment changed.")
    require(not env.is_symlink() and env.is_dir() and not any(env.iterdir()),
            "The retired beta environment fence changed.")


class InstalledBeta:
    """Only the installed project's local Docker engine and its original data volume."""

    def __init__(self, support, project):
        self.server = support / "server"
        self.project = project
        self.volume = project + "_db-data"
        self.docker = ["docker"]
        self.environment = {name: os.environ[name] for name in ("HOME", "PATH")}
        self.compose = ["compose", "--project-directory", str(self.server),
                        "-f", str(self.server / "compose.yaml"), "-p", project]

    def command(self, *arguments):
        try:
            return subprocess.check_output(self.docker + list(arguments), env=self.environment,
                                           stderr=subprocess.PIPE, text=True).strip()
        except (OSError, subprocess.CalledProcessError) as error:
            # Compose diagnostics can include interpolated settings.
            raise RuntimeError(f"Docker {arguments[0]} failed. Check the installed project's "
                               "local engine and retry.") from error

    def identify(self):
        context = self.command("context", "show")
        endpoint = self.command("context", "inspect", context, "--format", "{{.Endpoints.docker.Host}}")
        require(endpoint.startswith("unix:///"), "The installed beta requires a local Docker engine.")
        self.docker = ["docker", "--host", endpoint]
        engine = self.command("info", "--format", "{{.ID}}")
        volume = json.loads(self.command("volume", "inspect", self.volume))[0]
        labels = volume.get("Labels") or {}
        require(engine and volume["Name"] == self.volume and volume.get("CreatedAt")
                and labels.get("com.docker.compose.project") == self.project
                and labels.get("com.docker.compose.volume") == "db-data",
                "The original beta volume identity could not be verified.")
        return {"engine": engine, "volume": self.volume, "created": volume["CreatedAt"]}

    def containers(self):
        ids = self.command("ps", "-aq", "--no-trunc", "--filter",
                           "label=com.docker.compose.project=" + self.project).splitlines()
        services = {}
        if ids:
            # Format only the ownership fields, never container environment or credentials.
            rows = self.command("inspect", "--format",
                                "{{.Id}}\t{{json .Config.Labels}}\t{{json .Mounts}}", *ids)
            for row in rows.splitlines():
                cid, labels, mounts = row.split("\t")
                labels = json.loads(labels)
                service = labels.get("com.docker.compose.service")
                config = labels.get("com.docker.compose.project.config_files", "")
                require(Path(labels.get("com.docker.compose.project.working_dir", "")).resolve() == self.server
                        and Path(config).resolve() == self.server / "compose.yaml"
                        and service in ("api", "sweep", "backup", "db") and service not in services
                        and labels.get("com.docker.compose.oneoff", "").lower() == "false",
                        "Unexpected project container. Check the original beta before retrying.")
                if service == "db":
                    require(any(m.get("Name") == self.volume and m["Destination"] == "/var/lib/postgresql/data"
                                for m in json.loads(mounts)), "The database uses another volume.")
                services[service] = cid
        holders = self.command("ps", "-aq", "--no-trunc", "--filter", "volume=" + self.volume).splitlines()
        require(set(holders) == ({services["db"]} if "db" in services else set()),
                "Another container holds the original data volume.")
        if "db" in services:
            bindings, networks = self.command("container", "inspect", "--format",
                                              "{{json .HostConfig.PortBindings}}\t{{json .NetworkSettings.Networks}}",
                                              services["db"]).split("\t")
            networks = json.loads(networks)
            network = self.project + "_default"
            require(not json.loads(bindings) and set(networks) == {network},
                    "The original database has external port bindings or another network.")
            endpoints = json.loads(self.command("network", "inspect", "--format", "{{json .Containers}}", network))
            require(set(endpoints or {}) <= set(services.values()), "Another client is on the database network.")
        return services

    def remove(self, ids, timeout=30):
        if ids:
            self.command("stop", "--time", str(timeout), *ids)
            self.command("rm", *ids)

    def watermarks(self, db):
        sql = ("SELECT coalesce(json_agg(row_to_json(w) ORDER BY w.id), '[]') FROM "
               "(SELECT workspaces.id, count(events.seq) AS count, coalesce(max(events.seq), 0) AS last "
               "FROM workspaces LEFT JOIN events ON events.workspace_id = workspaces.id GROUP BY workspaces.id) w")
        result = self.command("exec", db, "sh", "-ec",
                              'exec psql -XAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" '
                              '-d leverage_production -c "$1"', "cutover", sql)
        marks = json.loads(result)
        require(marks, "No populated beta workspace was found.")
        return marks

    def preflight(self, expected):
        services = self.containers()
        require("db" in services, "Open the original beta once, quit it, and retry.")
        self.command("compose", "version")
        images = self.command(*self.compose, "config", "--images").splitlines()
        require(images, "The original Compose project has no configured images.")
        self.command("image", "inspect", "--format", "{{.Id}}", *images)
        db = services["db"]
        self.watermarks(db)
        versions = self.command("exec", db, "sh", "-ec",
                                'exec psql -XAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d leverage_production '
                                '-c "SELECT version FROM schema_migrations ORDER BY version"')
        require(hashlib.sha256((versions + "\n").encode()).hexdigest() == expected,
                "The original beta schema differs from the candidate. Upgrade through the matching beta first.")

    def freeze(self, archive):
        services = self.containers()
        db = services.pop("db", None)
        require(db, "Open the installed beta once to start its original database, quit it, and retry.")
        self.remove(list(services.values()))
        require(self.containers() == {"db": db}, "Another source writer appeared.")
        before = self.watermarks(db)
        job = self.compose + ["run", "--rm", "-T", "--no-deps", "--pull", "never", "backup"]
        try:
            self.command(*job, "bin/rails", "leverage:verify_log")
        except RuntimeError as error:
            raise RuntimeError("Source replay and audit did not complete. The source is still unfenced. "
                               "Reopen Leverage and inspect the original log before retrying.") from error
        # The released beta.6 bin/backup --once prunes daily dumps and updates
        # the source backup schedule. Export the same PostgreSQL custom archive
        # directly so a failed or cancelled cutover cannot change either.
        command = ["exec", db, "sh", "-ec",
                   'exec pg_dump --format=custom --no-owner --no-privileges -U "$POSTGRES_USER" leverage_production']
        with archive.open("wb") as copy:
            result = subprocess.run(self.docker + command, env=self.environment, stdout=copy, stderr=subprocess.PIPE)
            require(result.returncode == 0 and copy.tell() > 0, "The final PostgreSQL export failed.")
            os.fsync(copy.fileno())
        require(self.containers() == {"db": db} and self.watermarks(db) == before,
                "The source changed during the final export.")
        return before

    def retire(self, watermarks):
        services = self.containers()
        require(set(services) <= {"db"}, "Unexpected source writers behind the beta fence.")
        db = services.get("db")
        if db and self.command("inspect", "--format", "{{.State.Running}}", db) == "true":
            require(self.watermarks(db) == watermarks, "The parked source changed. Cancel and export it again.")
        self.remove(list(services.values()), timeout=120)

    def check_retired(self):
        require(not self.containers(), "The retired beta project is still occupied.")


def operate(support, project, action, source, receipt=None, target_profile=None):
    server = support / "server"
    require(not server.is_symlink() and server.is_dir(), "Select an existing installed beta support folder.")
    env = server / ".env"
    work = support / "runtime-cutover"
    path = work / "state.json"
    held = work / "original.env"
    archive = work / "source.dump"
    fd = os.open(support / "app.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "r+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError("Quit Leverage before changing the installed workspace.") from error
        identity = source.identify()
        require(not work.is_symlink(), "The cutover folder must belong to this installation.")
        if held.is_dir():
            # An interruption before the parking exchange or after the cancelling
            # exchange. The live env is authoritative and must be captured again.
            require(path.is_file() and env.is_file() and not env.is_symlink()
                    and not held.is_symlink() and not any(held.iterdir()), "Unexpected beta environment files.")
            held.rmdir()
            sync_dir(work)
        if path.exists():
            state = json.loads(path.read_text())
            require(state["version"] == 1 and state["support"] == str(support), "Unrecognized cutover checkpoint.")
            if state["phase"] != "cancelled" and not (action == "cancel" and not held.exists()
                    and state["phase"] in ("preparing", "exported", "cancelling")):
                require(state["identity"] == identity and state["project"] == project,
                        "The original source identity changed.")
        else:
            require(action == "prepare", "There is no cutover to resume.")
            require(not work.exists() or {p.name for p in work.iterdir()} <= {"state.partial"},
                    "Unrecognized cutover folder.")
            state = {"version": 1, "support": str(support), "phase": "preparing"}

        phase = state["phase"]
        require(phase in ("preparing", "exported", "fenced", "cancelling", "cancelled", "handed-off"),
                "Unknown cutover checkpoint.")
        if action == "cancel":
            require(phase != "handed-off", "Target writes may exist. Use a verified reverse restore.")
            if phase != "cancelled":
                if held.exists():
                    require(digest(held) == state["env_sha256"], "Saved beta environment changed.")
                    check_environment(env, held, state)
                    save(path, state, "cancelling")
                    exchange_environment(env, held)
                    held.rmdir()
                    sync_dir(work)
                else:
                    require(phase != "fenced" and env.is_file() and not env.is_symlink(),
                            "The saved beta environment is missing.")
                save(path, state, "cancelled")
            return state

        require(phase != "cancelling", "Finish the interrupted cancel before retrying.")
        if phase in ("cancelled", "preparing", "exported"):
            require(action == "prepare", "Finish preparing the source before handoff.")
            if not held.exists():
                require(isinstance(target_profile, dict) and target_profile.get("version") == 1
                        and re.fullmatch("[0-9a-f]{64}", str(target_profile.get("schema")))
                        and str(target_profile.get("system_identifier", "")).isdigit()
                        and all(isinstance(target_profile.get(k), str) and target_profile[k] for k in ("build", "database")),
                        "Supply the candidate database profile before preparing the source.")
                source.preflight(target_profile["schema"])
                work.mkdir(mode=0o700, exist_ok=True)
                sync_dir(support)
                state.update(identity=identity, project=project, env_sha256=digest(env), target=target_profile)
                save(path, state, "preparing")
                # A previous process may have exited while the beta could still reopen.
                # Always export again until the old password has been parked.
                partial = work / "source.partial"
                partial.unlink(missing_ok=True)
                os.close(os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
                try:
                    state["workspaces"] = source.freeze(partial)
                    state["sha256"] = digest(partial)
                    state["generation"] = secrets.token_hex(32)
                    state.pop("destination", None)
                    os.replace(partial, archive)
                    save(path, state, "exported")
                finally:
                    partial.unlink(missing_ok=True)
                park_environment(env, held)
            require(state["phase"] == "exported", "The parked environment has no completed export.")
            check_environment(env, held, state)
            require(digest(archive) == state["sha256"], "The final source archive changed.")
            source.retire(state["workspaces"])
            source.check_retired()
            save(path, state, "fenced")
        else:
            check_environment(env, held, state)
            require(digest(archive) == state["sha256"], "The final source archive changed.")
            source.check_retired()

        if action == "handoff":
            require(receipt and receipt.is_file(), "Supply the target staging receipt.")
            target = json.loads(receipt.read_text())
            require(isinstance(target, dict) and target.get("version") == 1
                    and target.get("sha256") == state["sha256"] and target.get("generation") == state["generation"]
                    and re.fullmatch("[0-9a-f]{64}", str(target.get("stage_id")))
                    and all(target.get(k) == v for k, v in state["target"].items()),
                    "The target staging receipt does not match this export.")
            if state["phase"] == "handed-off":
                require(target == state["destination"], "This export was already handed to another target.")
            else:
                state["destination"] = target
                save(path, state, "handed-off")
        return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "cancel", "handoff"))
    parser.add_argument("--support", type=Path, required=True, help="installed beta support folder")
    parser.add_argument("--project", required=True, help="original installed beta Compose project")
    parser.add_argument("--stage-receipt", type=Path, help="receipt written by the destination staging restore")
    parser.add_argument("--target-profile", type=Path, help="profile from the candidate's bin/restore --target-profile")
    args = parser.parse_args()
    if (args.action == "handoff") != bool(args.stage_receipt) or (args.action == "prepare") != bool(args.target_profile):
        parser.error("prepare requires --target-profile and handoff requires --stage-receipt")
    support = args.support.resolve(strict=True)
    require(re.fullmatch(r"[a-z0-9][a-z0-9_-]*", args.project), "Invalid Compose project name.")
    os.umask(0o077)
    state = operate(support, args.project, args.action, InstalledBeta(support, args.project), args.stage_receipt,
                    json.loads(args.target_profile.read_text()) if args.target_profile else None)
    print(f"Source {state['phase']}. Checkpoint: {support / 'runtime-cutover' / 'state.json'}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, KeyError, OSError) as error:
        sys.exit(f"Cutover stopped: {error}")
