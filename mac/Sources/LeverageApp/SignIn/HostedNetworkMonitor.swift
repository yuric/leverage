import Foundation
import Network

/// The app uses the transition from unavailable to available to revalidate immediately.
enum HostedNetworkMonitor {
    static func changes() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in continuation.yield(path.status == .satisfied) }
            continuation.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "com.ageoflever.account-network"))
        }
    }
}
