"""Keep the offline workspace on the clock used by its Mac release permit."""
from pathlib import Path
import socket
import struct
import time


def synchronize(connection, monotonic, wall, set_wall):
    sent = monotonic()
    connection.sendall(b"?")
    with connection.makefile("rb") as stream:
        sample = stream.read(8)
    elapsed = monotonic() - sent
    if len(sample) != 8 or elapsed > 500_000_000:
        return False
    host_ns = struct.unpack("!Q", sample)[0] + elapsed // 2
    # Do not step a running database for small scheduler or transport jitter.
    if not 946_684_800_000_000_000 <= host_ns < 2**63:
        return False
    if abs(host_ns - wall()) > 250_000_000:
        set_wall(host_ns)
    return True


def serve():
    ready = Path("/run/leverage-clock-ready")
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as server:
        server.bind((socket.VMADDR_CID_ANY, 52404))
        server.listen(4)
        Path("/dev/hvc0").write_text("\nLEVERAGE_PROBE_CLOCK_READY\n")
        # Count missed exchanges. On resume a single outstanding accept can
        # time out immediately, even after an entire night of host sleep.
        server.settimeout(10)
        missed = 0
        while missed < 5:
            try:
                connection, peer = server.accept()
            except TimeoutError:
                missed += 1
                continue
            with connection:
                if peer[0] != socket.VMADDR_CID_HOST:
                    continue
                connection.settimeout(2)
                try:
                    accepted = synchronize(connection, time.monotonic_ns, time.time_ns,
                                           lambda ns: time.clock_settime_ns(time.CLOCK_REALTIME, ns))
                except (ConnectionError, TimeoutError):
                    accepted = False
                if accepted:
                    missed = 0
                    if not ready.exists():
                        ready.touch()
                else:
                    missed += 1
        raise RuntimeError("The workspace lost its Mac clock.")


if __name__ == "__main__":
    serve()
