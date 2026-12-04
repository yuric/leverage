import AppKit
import Darwin
import Dispatch

// Exercise the same bidirectional relay that holds the signed guest's HTTP
// connections. A full server wait plus response processing can exceed 30 s.
func sockets() -> [Int32] {
    var pair = [Int32](repeating: -1, count: 2)
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    precondition(setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
    return pair
}

func exchange(_ byte: UInt8, from source: Int32, to destination: Int32) {
    var sent = byte, received: UInt8 = 0
    precondition(write(source, &sent, 1) == 1)
    precondition(read(destination, &received, 1) == 1 && received == byte)
}

signal(SIGPIPE, SIG_IGN)
let client = sockets(), guest = sockets()
let finished = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    RehearsalBridge.relay(client[1], guest[1])
    close(guest[1])
    finished.signal()
}
exchange(1, from: client[0], to: guest[0])
sleep(31)
exchange(2, from: guest[0], to: client[0])
// A second request can use the same connection.
exchange(3, from: client[0], to: guest[0])
exchange(4, from: guest[0], to: client[0])
close(client[0])
close(guest[0])
precondition(finished.wait(timeout: .now() + 3) == .success)

#if LEVERAGE_MANAGED_CANDIDATE
// Exercise the signed launcher's dispatchMain entry point. Posting a wake
// must not synchronously wait on Cocoa's main operation queue.
let observer = RehearsalBridge.observeWake { exit(EXIT_SUCCESS) }
DispatchQueue.main.async {
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
}
DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(EXIT_FAILURE) }
withExtendedLifetime(observer) { dispatchMain() }
#endif
