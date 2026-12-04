"""Serve one host health probe over virtio, using the real loopback API."""

import socket

request = b"GET /v1/health HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"
with socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM) as listener:
    listener.bind((socket.VMADDR_CID_ANY, 52401))
    listener.listen(1)
    listener.settimeout(30)
    connection, peer = listener.accept()
    with connection:
        if peer[0] != socket.VMADDR_CID_HOST:
            raise ValueError("Expected the Mac host")
        connection.settimeout(5)
        received = bytearray()
        while len(received) < len(request):
            part = connection.recv(len(request) - len(received))
            if not part:
                raise EOFError("Incomplete health request")
            received.extend(part)
        if received != request:
            raise ValueError("Unexpected health request")
        with socket.create_connection(("127.0.0.1", 3000), timeout=5) as api:
            api.sendall(request)
            while part := api.recv(8192):
                connection.sendall(part)
