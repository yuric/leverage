#!/usr/bin/env python3
"""Fence and export an installed Compose workspace for a same-schema candidate."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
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


def park_environment(env, held):
    require(not held.exists(), "The saved beta environment already exists.")
    env.rename(held)
    sync_dir(held.parent)
    sync_dir(env.parent)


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

    def remove(self, ids):
        if ids:
            self.command("stop", *ids)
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

    def freeze(self, archive):
        services = self.containers()
        db = services.pop("db", None)
        require(db, "Open the installed beta once to start its original database, quit it, and retry.")
        self.remove(list(services.values()))
        require(self.containers() == {"db": db}, "Another source writer appeared.")
        before = self.watermarks(db)
        job = self.compose + ["run", "--rm", "-T", "--no-deps", "--pull", "never", "backup"]
        self.command(*job, "bin/rails", "leverage:verify_log")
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

    def retire(self):
        services = self.containers()
        require(set(services) <= {"db"}, "Unexpected source writers behind the beta fence.")
        self.remove(list(services.values()))

    def check_retired(self):
        require(not self.containers(), "The retired beta project is still occupied.")


def operate(support, project, action, source, staged_sha256=None):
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
        if path.exists():
            state = json.loads(path.read_text())
            require(state["version"] == 1 and state["identity"] == identity
                    and state["project"] == project and state["support"] == str(support),
                    "The original source identity changed.")
        else:
            require(action == "prepare", "There is no cutover to resume.")
            require(not work.exists() or {p.name for p in work.iterdir()} <= {"state.partial"},
                    "Unrecognized cutover folder.")
            work.mkdir(mode=0o700, exist_ok=True)
            sync_dir(support)
            state = {"version": 1, "identity": identity, "support": str(support), "project": project,
                     "env_sha256": digest(env)}
            save(path, state, "preparing")

        phase = state["phase"]
        require(phase in ("preparing", "exported", "fenced", "cancelling", "cancelled", "handed-off"),
                "Unknown cutover checkpoint.")
        if action == "cancel":
            require(phase != "handed-off", "Target writes may exist. Use a verified reverse restore.")
            if phase != "cancelled":
                save(path, state, "cancelling")
                if held.exists():
                    require(digest(held) == state["env_sha256"], "Saved beta environment changed.")
                    if env.exists():
                        check_environment(env, held, state)
                        env.rmdir()
                    held.rename(env)
                    sync_dir(env.parent)
                    sync_dir(work)
                require(digest(env) == state["env_sha256"], "The original beta environment changed.")
                save(path, state, "cancelled")
            return state

        require(phase != "cancelling", "Finish the interrupted cancel before retrying.")
        if phase == "cancelled":
            require(action == "prepare", "Prepare a fresh source archive before handoff.")
            state["env_sha256"] = digest(env)
            save(path, state, "preparing")
            phase = "preparing"

        if phase in ("preparing", "exported"):
            require(action == "prepare", "Finish preparing the source before handoff.")
            if not held.exists():
                require(digest(env) == state["env_sha256"], "The installed beta environment changed.")
                # A previous process may have exited while the beta could still reopen.
                # Always export again until the old password has been parked.
                partial = work / "source.partial"
                partial.unlink(missing_ok=True)
                os.close(os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
                try:
                    state["workspaces"] = source.freeze(partial)
                    state["sha256"] = digest(partial)
                    os.replace(partial, archive)
                    save(path, state, "exported")
                finally:
                    partial.unlink(missing_ok=True)
                park_environment(env, held)
            require(state["phase"] == "exported", "The parked environment has no completed export.")
            if not env.exists():
                env.mkdir(mode=0o700)
                sync_dir(server)
            check_environment(env, held, state)
            require(digest(archive) == state["sha256"], "The final source archive changed.")
            source.retire()
            source.check_retired()
            save(path, state, "fenced")
        else:
            check_environment(env, held, state)
            require(digest(archive) == state["sha256"], "The final source archive changed.")
            source.check_retired()

        if action == "handoff":
            require(staged_sha256 == state["sha256"], "The staged archive digest must match the final source archive.")
            if state["phase"] != "handed-off":
                save(path, state, "handed-off")
        return state


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "cancel", "handoff"))
    parser.add_argument("--support", type=Path, required=True, help="installed beta support folder")
    parser.add_argument("--project", required=True, help="original installed beta Compose project")
    parser.add_argument("--staged-sha256", help="digest of the archive successfully staged at the destination")
    args = parser.parse_args()
    if (args.action == "handoff") != bool(args.staged_sha256):
        parser.error("--staged-sha256 is required for handoff only")
    support = args.support.resolve(strict=True)
    require(re.fullmatch(r"[a-z0-9][a-z0-9_-]*", args.project), "Invalid Compose project name.")
    os.umask(0o077)
    state = operate(support, args.project, args.action, InstalledBeta(support, args.project), args.staged_sha256)
    print(f"Source {state['phase']}. Checkpoint: {support / 'runtime-cutover' / 'state.json'}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, KeyError, OSError) as error:
        sys.exit(f"Cutover stopped: {error}")
