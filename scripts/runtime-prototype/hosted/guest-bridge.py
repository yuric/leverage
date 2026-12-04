"""Connect the private workspace to the Mac and its fixed hosted authority."""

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


if __name__ == "__main__":
    authority = socketserver.ThreadingTCPServer(("127.0.0.2", 443), Authority)
    workspace = VsockServer((socket.VMADDR_CID_ANY, 52401), Workspace)
    authority.daemon_threads = True
    workspace.daemon_threads = True
    threading.Thread(target=authority.serve_forever, daemon=True).start()
    threading.Thread(target=workspace.serve_forever, daemon=True).start()
    # Only this private guest's host can signal the end of its rehearsal.
    with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as finish:
        finish.bind((socket.VMADDR_CID_ANY, 52403))
        finish.listen(1)
        if sys.argv[1:] != ["--managed"]:
            finish.settimeout(900)
        connection, address = finish.accept()
        with connection:
            if address[0] != socket.VMADDR_CID_HOST or connection.recv(16) != b"stop\n":
                raise RuntimeError("Invalid shutdown request")
