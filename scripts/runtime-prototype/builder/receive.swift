import Darwin
import Foundation
import Virtualization

/// Receives one small OCI archive from the synthetic static-site build.
final class Receipt: NSObject, VZVirtioSocketListenerDelegate, VZVirtualMachineDelegate {
    let archive: URL
    var received = false
    var guestCompleted = false
    private var accepted = false

    init(archive: URL) { self.archive = archive }

    func listener(_ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
                  from socketDevice: VZVirtioSocketDevice) -> Bool {
        guard !accepted else { return false }
        accepted = true
        DispatchQueue.global().async {
            let fd = connection.fileDescriptor
            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK) != -1,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { exit(EXIT_FAILURE) }
            let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            do {
                var data = Data()
                while let chunk = try stream.read(upToCount: 65536), !chunk.isEmpty {
                    guard data.count + chunk.count <= 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                    data.append(chunk)
                }
                guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                try data.write(to: self.archive, options: .withoutOverwriting)
                DispatchQueue.main.sync { self.received = true }
                try stream.write(contentsOf: Data("stored\n".utf8))
                withExtendedLifetime(connection) {}
            } catch { exit(EXIT_FAILURE) }
        }
        return true
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        exit(received && guestCompleted ? EXIT_SUCCESS : EXIT_FAILURE)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { exit(EXIT_FAILURE) }
}
