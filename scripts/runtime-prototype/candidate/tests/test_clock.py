"""Exercise the guest clock protocol without changing the test Mac's clock."""
import importlib.util
from pathlib import Path
import socket
import struct
import threading
import unittest

path = Path(__file__).resolve().parents[1] / "guest-clock.py"
spec = importlib.util.spec_from_file_location("guest_clock", path)
clock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(clock)


class ClockTests(unittest.TestCase):
    def sample(self, sample, elapsed, now):
        client, host = socket.socketpair()
        def supply():
            with host:
                if host.recv(1) == b"?":
                    host.sendall(sample)
        thread = threading.Thread(target=supply)
        thread.start()
        applied = []
        ticks = iter((0, elapsed))
        with client:
            accepted = clock.synchronize(client, lambda: next(ticks), lambda: now, applied.append)
        thread.join()
        return accepted, applied

    def test_sleep_drift_is_corrected_with_half_the_round_trip_delay(self):
        now = 1_800_000_000_000_000_000
        self.assertEqual(self.sample(struct.pack("!Q", now), 1_000_000, now - 120_000_000_000),
                         (True, [now + 500_000]))

    def test_on_time_guest_is_left_running_and_slow_or_partial_samples_are_rejected(self):
        now = 1_800_000_000_000_000_000
        sample = struct.pack("!Q", now)
        self.assertEqual(self.sample(sample, 1_000_000, now), (True, []))
        self.assertEqual(self.sample(sample, 2_000_000_000, now), (False, []))
        self.assertEqual(self.sample(sample[:4], 1_000_000, now), (False, []))


if __name__ == "__main__":
    unittest.main()
