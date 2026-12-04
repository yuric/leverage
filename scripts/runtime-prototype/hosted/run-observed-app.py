"""Own the private app process group while an independent observer checks its window."""

import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def supervise(command, evidence, timeout=900, shutdown_wait=5, observer=None, grace=90):
    deadline = time.monotonic() + timeout
    with subprocess.Popen(command, start_new_session=True) as app:
        try:
            pending = evidence / "app-pid.tmp"
            pending.write_text(f"{app.pid}\n")
            pending.replace(evidence / "app-pid")
            while app.poll() is None:
                if time.monotonic() >= deadline or (evidence / "abort").exists():
                    (evidence / "deadline").write_text("Observer ended early. Verify the session revocation receipt.\n")
                    if observer:
                        try:
                            subprocess.run([observer, str(app.pid), "quit"], timeout=5, check=True)
                            app.wait(timeout=grace)
                            return 1
                        except (OSError, subprocess.SubprocessError):
                            pass
                    if app.poll() is None:
                        os.killpg(app.pid, signal.SIGTERM)
                        try:
                            app.wait(timeout=shutdown_wait)
                        except subprocess.TimeoutExpired:
                            os.killpg(app.pid, signal.SIGKILL)
                    return 1
                time.sleep(0.1)
            return app.returncode
        finally:
            if app.poll() is None:
                os.killpg(app.pid, signal.SIGKILL)


if __name__ == "__main__":
    state = Path(sys.argv[2])
    sys.exit(supervise([sys.argv[1]], state, observer=state / "observe"))
