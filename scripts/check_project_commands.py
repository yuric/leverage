"""Run installed CLIs in throwaway Git worktrees with an offline model fixture (FR-217)."""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]


class Fixture(BaseHTTPRequestHandler):
    """Script the CLI's own tool calls. No credentials or provider service."""

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.reached = True
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"online")

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path.startswith("/v1/messages"):
            events = self.claude(json.loads(raw)["model"])
        elif self.path == "/v1/responses":
            events = self.codex()
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event in events:
            self.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())

    def claude(self, model):
        calls = self.server.claude
        ident = f"call_{len(calls)}"
        if calls:
            block = dict(type="tool_use", id=ident, name="Bash", input={})
            delta = dict(type="input_json_delta", partial_json=json.dumps({"command": calls.pop(0)}))
            stop = "tool_use"
        else:
            block = dict(type="text", text="")
            delta = dict(type="text_delta", text="LEVERAGE-EVIDENCE: receipt")
            stop = "end_turn"
        msg = dict(type="message", id=ident, role="assistant", model=model, content=[],
                   stop_reason=None, stop_sequence=None, usage=dict(input_tokens=3, output_tokens=0))
        return [
            dict(type="message_start", message=msg),
            dict(type="content_block_start", index=0, content_block=block),
            dict(type="content_block_delta", index=0, delta=delta),
            dict(type="content_block_stop", index=0),
            dict(type="message_delta", delta=dict(stop_reason=stop, stop_sequence=None), usage=dict(output_tokens=10)),
            dict(type="message_stop"),
        ]

    def codex(self):
        calls = self.server.codex
        ident = f"item_{len(calls)}"
        if calls:
            item = dict(type="function_call", id=ident, call_id=ident, name="exec_command",
                        arguments=json.dumps(dict(cmd=calls.pop(0))))
        else:
            item = dict(type="message", role="assistant", id=ident,
                        content=[dict(type="output_text", text="LEVERAGE-EVIDENCE: receipt")])
        return [
            dict(type="response.created", response=dict(id=ident)),
            dict(type="response.output_item.done", output_index=0, item=item),
            dict(type="response.completed", response=dict(id=ident, status="completed", output=[item],
                 usage=dict(input_tokens=2, output_tokens=3, total_tokens=5))),
        ]


def prepare(home, endpoint):
    name = home.name
    tool = shutil.which(name)
    if not tool:
        raise SystemExit(f"{name} is not installed")
    work = home / "work"
    work.mkdir(parents=True)
    env = dict(HOME=str(home), PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
               TMPDIR=str(home), LANG="en_US.UTF-8")
    subprocess.run(["git", "init", "-q", "--separate-git-dir", str(home / "metadata")], cwd=work, env=env, check=True)
    (work / "Makefile").write_text(
        "check:\n\t@echo OK > receipt\nunlisted:\n\t@echo WRONG > unlisted\n"
        "offline:\n\t@echo attempt >> attempts\n"
        f"\t@curl -fsS --max-time 2 {endpoint}/ping > reach\n")
    if name == "claude":
        env.update(ANTHROPIC_BASE_URL=endpoint, ANTHROPIC_API_KEY="local-fixture",
                   CLAUDE_CONFIG_DIR=str(home / ".claude"), CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
                   DISABLE_AUTOUPDATER="1")
    else:
        config = home / ".codex"
        config.mkdir()
        env["CODEX_HOME"] = str(config)
        (config / "config.toml").write_text(
            'model_provider="fixture"\nmodel="gpt-5.4"\n[model_providers.fixture]\nname="fixture"\n'
            f'base_url="{endpoint}/v1"\nwire_api="responses"\n')
    version = subprocess.check_output([tool, "--version"], env=env, cwd=work, text=True, timeout=20).strip()
    (home / "version").write_text(version)
    print(version, flush=True)
    script = home / "fixture"
    command = shlex.join(["/usr/bin/env", "-i", *(f"{k}={v}" for k, v in env.items()), tool])
    script.write_text('#!/bin/sh\nexec ' + command + ' "$@"\n')
    script.chmod(0o700)


def main():
    if "CI" in os.environ or any(k.startswith("LEVERAGE_REAL_") for k in os.environ):
        raise SystemExit("Run the local fixture outside CI without real provider settings.")
    with tempfile.TemporaryDirectory() as scratch, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        root = Path(scratch).resolve()
        server.reached = False
        server.claude = ["make check", "make unlisted", "make check && make unlisted", "make offline"]
        server.codex = ["make check", "make offline"]
        threading.Thread(target=server.serve_forever, daemon=True).start()
        for name in ("claude", "codex"):
            prepare(root / name, f"http://127.0.0.1:{server.server_port}")
        git = root / "git"
        # SwiftPM itself probes Git. Arm the recorder only while the runner test is active.
        git.write_text("#!/bin/sh\nif [ -f " + shlex.quote(str(root / "running")) + " ]; then\n"
                       "  touch " + shlex.quote(str(root / "git-called")) + "\n  exit 1\nfi\n"
                       "exec " + shlex.quote(shutil.which("git")) + ' "$@"\n')
        git.chmod(0o700)
        subprocess.run([sys.executable, "-I", "scripts/swift_test_complete.py", "--package-path", "mac",
                        "--scratch-path", os.getenv("LEVERAGE_E2E_SCRATCH", str(root / "build")),
                        "--jobs", "4", "--no-parallel", "--filter", "ProjectChecksTests.installedTools"],
                       cwd=ROOT, env=dict(os.environ, LEVERAGE_ONLY="runner", PATH=str(root) + ":" + os.environ["PATH"],
                                          LEVERAGE_PROJECT_CHECK_FIXTURE=str(root)), check=True)
        server.shutdown()
        if (root / "git-called").exists():
            raise SystemExit("Unexpected git invocation")
        if server.reached or server.claude or server.codex:
            raise SystemExit("Unexpected network access or missing tool call")
        for name in ("claude", "codex"):
            home = root / name
            work = home / "work"
            if ((work / "receipt").read_text() != "OK\n" or (work / "unlisted").exists()
                    or (work / "attempts").read_text() != "attempt\n" or (home / "metadata/index").exists()
                    or list((home / "metadata/refs/heads").iterdir())):
                raise SystemExit(f"Unexpected {name} worktree result")
            print(f"{name}: approved check ran, network blocked, no retry, no staging or commit")


if __name__ == "__main__":
    main()
