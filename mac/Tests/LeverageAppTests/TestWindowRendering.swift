import AppKit
import Foundation
import LeverageTestSupport
import Vision

/// How the app tests put a window on screen and read text from a drawing,
/// so that a whole run of the lane cannot exhaust the dispatch threads.
///
/// Ordering a window in starts its appearance animation, an `NSAnimation`
/// that AppKit runs on a dispatch worker. In the test process that
/// animation never ends, so each window ordered in keeps one worker for the
/// rest of the run, even after the window closes. Once a run has ordered
/// in enough windows, dispatch reaches its thread limit, and text
/// recognition, which waits for a worker, blocks the main thread forever.
extension NSWindow {
    /// Orders the window in, behind the others or in front, with no
    /// appearance animation.
    func orderInWithoutAnimation(front: Bool = false) {
        animationBehavior = .none
        if front { orderFront(nil) } else { orderBack(nil) }
    }
}

/// Text recognition with a time limit, so a stuck recognition fails the test
/// instead of stopping the run.
enum RecognizedText {
    struct TimedOut: Error, CustomStringConvertible {
        let seconds: TimeInterval
        var description: String {
            "text recognition did not finish within \(Int(seconds)) seconds; the process may be out of dispatch threads"
        }
    }

    /// One minute, times the run's patience.
    static let limit: TimeInterval = 60 * Patience.factor

    /// The text Vision finds in `image`, read in US English, or nil when
    /// Vision gives no results. Vision runs on a thread of its own, so the
    /// caller's wait can end even when Vision cannot get a dispatch worker;
    /// at the limit the request is cancelled, so that thread ends too.
    static func observations(
        in image: CGImage, languageCorrection: Bool = true, limit: TimeInterval = limit
    ) throws -> [VNRecognizedTextObservation]? {
        let request = Unchecked(VNRecognizeTextRequest())
        request.value.recognitionLanguages = ["en-US"]
        request.value.usesLanguageCorrection = languageCorrection
        return try withTimeLimit(limit, cancel: { request.value.cancel() }) {
            try VNImageRequestHandler(cgImage: image).perform([request.value])
            return request.value.results
        }
    }

    /// Runs `body` on a thread of its own and waits up to `limit` seconds.
    /// When the limit passes first, it calls `cancel`, which must make `body`
    /// return soon, and throws `TimedOut`.
    static func withTimeLimit<Value>(
        _ limit: TimeInterval, cancel: () -> Void, _ body: @escaping @Sendable () throws -> Value
    ) throws -> Value {
        let outcome = Unchecked<Result<Value, any Error>?>(nil)
        let finished = DispatchSemaphore(value: 0)
        let worker = Thread {
            let result = Result { try body() }
            outcome.lock.withLock { outcome.value = result }
            finished.signal()
        }
        worker.name = "Text recognition"
        worker.start()
        guard finished.wait(timeout: .now() + limit) == .success else {
            cancel()
            throw TimedOut(seconds: limit)
        }
        return try outcome.lock.withLock { outcome.value }!.get()
    }

    /// A value the caller and the recognition thread share: the request,
    /// which the caller touches only to cancel it, or the outcome, written
    /// under the lock before the semaphore is signalled.
    private final class Unchecked<Value>: @unchecked Sendable {
        let lock = NSLock()
        var value: Value
        init(_ value: Value) { self.value = value }
    }
}
