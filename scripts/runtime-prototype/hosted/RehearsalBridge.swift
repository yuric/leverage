import Darwin
import Foundation
import Virtualization

/// Private rehearsal endpoints. The guest has no NIC. TLS stays between
/// Rails and its compiled account origin, and only loopback reaches the API.
final class RehearsalBridge: NSObject, VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private let state: URL
    private let device: VZVirtioSocketDevice
    private let port: UInt16

    init(state: URL, device: VZVirtioSocketDevice, ports: ClosedRange<UInt16>) throws {
        self.state = state
        self.device = device
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout.size(ofValue: address))
        let bound = ports.contains { candidate in
            address.sin_port = candidate.bigEndian
            return withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, size) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &size) == 0
                }
            }
        }
        guard bound else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        port = UInt16(bigEndian: address.sin_port)
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: 52402)
        let incoming = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        incoming.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            self.device.connect(toPort: 52401) { result in
                guard case .success(let connection) = result else { close(client); return }
                DispatchQueue.global().async { Self.relay(client, connection) }
            }
        }
        incoming.setCancelHandler { close(fd) }
        source = incoming
        incoming.resume()
    }

    func ready() throws {
        try Data("http://127.0.0.1:\(port)\n".utf8).write(to: state.appendingPathComponent("endpoint"), options: .atomic)
        let poll = DispatchSource.makeTimerSource(queue: .main)
        poll.schedule(deadline: .now(), repeating: 1)
        poll.setEventHandler { [weak self] in
            guard let self, FileManager.default.fileExists(atPath: self.state.appendingPathComponent("finish").path) else { return }
            self.timer?.cancel()
            self.device.connect(toPort: 52403) { result in
                guard case .success(let connection) = result else { exit(EXIT_FAILURE) }
                try? FileHandle(fileDescriptor: connection.fileDescriptor, closeOnDealloc: false)
                    .write(contentsOf: Data("stop\n".utf8))
            }
        }
        timer = poll
        poll.resume()
    }

    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        DispatchQueue.global().async {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var head: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo("accounts.ageoflever.com", "443", &hints, &head) == 0 else { return }
            defer { freeaddrinfo(head) }
            var cursor = head
            while let address = cursor?.pointee {
                let fd = socket(address.ai_family, address.ai_socktype, address.ai_protocol)
                if fd >= 0 {
                    if Darwin.connect(fd, address.ai_addr, address.ai_addrlen) == 0 {
                        Self.relay(fd, connection)
                        return
                    }
                    close(fd)
                }
                cursor = address.ai_next
            }
        }
        return true
    }

    private static func relay(_ tcp: Int32, _ connection: VZVirtioSocketConnection) {
        withExtendedLifetime(connection) { relay(tcp, connection.fileDescriptor) }
    }

    static func relay(_ tcp: Int32, _ link: Int32) {
        defer { close(tcp) }
        for fd in [tcp, link] {
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) == 0 else { return }
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
            var limit = timeval(tv_sec: 15, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
        }
        var peers = [pollfd(fd: tcp, events: Int16(POLLIN), revents: 0),
                     pollfd(fd: link, events: Int16(POLLIN), revents: 0)]
        var buffer = [UInt8](repeating: 0, count: 32768)
        while peers.contains(where: { $0.fd >= 0 }) {
            // The workspace can hold GET /next for 30 seconds. Its Mac
            // clients allow another 15 seconds for the HTTP response.
            let result = Darwin.poll(&peers, 2, 60_000)
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { return }
            for i in peers.indices where peers[i].revents != 0 {
                let target = i == 0 ? link : tcp
                let count = Darwin.read(peers[i].fd, &buffer, buffer.count)
                guard count >= 0 else { return }
                if count == 0 {
                    peers[i].fd = -1
                    _ = shutdown(target, SHUT_WR)
                    continue
                }
                var offset = 0
                while offset < count {
                    let wrote = buffer.withUnsafeBytes { Darwin.write(target, $0.baseAddress! + offset, count - offset) }
                    guard wrote > 0 else { return }
                    offset += wrote
                }
            }
        }
    }
}
