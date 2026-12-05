"""Connect the private workspace to the Mac and its fixed hosted authority."""

from pathlib import Path
import selectors
import socket
import socketserver
import threading
import sys


def relay(left, right):
    with selectors.DefaultSelector() as poll:
        poll.register(left, selectors.EVENT_READ, right)
        poll.register(right, selectors.EVENT_READ, left)
        while poll.get_map():
            for key, _ in poll.select(30):
                data = key.fileobj.recv(32768)
                if data:
                    key.data.sendall(data)
                else:
                    poll.unregister(key.fileobj)
                    key.data.shutdown(socket.SHUT_WR)


class Authority(socketserver.BaseRequestHandler):
    def handle(self):
        with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as link:
            link.settimeout(15)
            link.connect((socket.VMADDR_CID_HOST, 52402))
            relay(self.request, link)


class Workspace(socketserver.BaseRequestHandler):
    def handle(self):
        if self.client_address[0] == socket.VMADDR_CID_HOST:
            with socket.create_connection(("127.0.0.1", 3000), timeout=15) as api:
                relay(self.request, api)


class VsockServer(socketserver.ThreadingTCPServer):
    address_family = socket.AF_VSOCK

    def server_bind(self):
        self.socket.bind(self.server_address)


def wait_for_shutdown(finish, announce=None):
    finish.bind((socket.VMADDR_CID_ANY, 52403))
    finish.listen(1)
    if announce is None:
        finish.settimeout(900)
    else:
        # Both data servers already listen. A host that sees READY can
        # now send the very first shutdown request without racing bind().
        announce()
    connection, address = finish.accept()
    with connection:
        if address[0] != socket.VMADDR_CID_HOST:
            raise RuntimeError("Invalid shutdown peer")
        connection.settimeout(3)
        with connection.makefile("rb") as stream:
            if stream.readline(6) != b"stop\n":
                raise RuntimeError("Invalid shutdown request")


if __name__ == "__main__":
    authority = socketserver.ThreadingTCPServer(("127.0.0.2", 443), Authority)
    workspace = VsockServer((socket.VMADDR_CID_ANY, 52401), Workspace)
    authority.daemon_threads = True
    workspace.daemon_threads = True
    threading.Thread(target=authority.serve_forever, daemon=True).start()
    threading.Thread(target=workspace.serve_forever, daemon=True).start()
    # Only this private guest's host can signal the end of its rehearsal.
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as finish:
        if sys.argv[1:] == ["--managed"]:
            wait_for_shutdown(finish, lambda: Path("/dev/hvc0").write_text("\nLEVERAGE_REHEARSAL_BRIDGE_READY\n"))
        else:
            wait_for_shutdown(finish)
