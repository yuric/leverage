"""Run the private app with a deadline while its external observer inspects its windows."""

import subprocess
import sys
from pathlib import Path


def supervise(command, evidence, timeout=720, shutdown_wait=5):
    with subprocess.Popen(command) as app:
        try:
            pending = evidence / "app-pid.tmp"
            pending.write_text(f"{app.pid}\n")
            pending.replace(evidence / "app-pid")
            return app.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            (evidence / "deadline").write_text(
                "Private app deadline reached. Session revocation unconfirmed.\n"
            )
            app.terminate()
            try:
                app.wait(timeout=shutdown_wait)
            except subprocess.TimeoutExpired:
                app.kill()
            return 1
        finally:
            if app.poll() is None:
                app.kill()


if __name__ == "__main__":
    sys.exit(supervise([sys.argv[1]], Path(sys.argv[2])))
