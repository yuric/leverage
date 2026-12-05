"""Exercise first-ready shutdown without a signed VM in CI."""
import importlib.util
from pathlib import Path
import socket
import unittest
from unittest.mock import patch

source = Path(__file__).resolve().parents[2] / "hosted/guest-bridge.py"
spec = importlib.util.spec_from_file_location("guest_bridge", source)
bridge = importlib.util.module_from_spec(spec)
with patch.object(socket, "AF_VSOCK", 40, create=True):
    spec.loader.exec_module(bridge)


class ReadyTests(unittest.TestCase):
    def test_shutdown_can_be_sent_as_soon_as_ready_is_announced(self):
        events = []
        client, guest = socket.socketpair()
        class Listener:
            def bind(self, address):
                events.append(("bind", address))

            def listen(self, backlog):
                events.append("listen")

            def accept(self):
                return guest, (2, 1234)

        def ready():
            self.assertEqual(events, [("bind", (0xFFFFFFFF, 52403)), "listen"])
            client.sendall(b"stop\n")

        with client, guest, patch.object(socket, "VMADDR_CID_ANY", 0xFFFFFFFF, create=True), \
                patch.object(socket, "VMADDR_CID_HOST", 2, create=True):
            bridge.wait_for_shutdown(Listener(), ready)


if __name__ == "__main__":
    unittest.main()
