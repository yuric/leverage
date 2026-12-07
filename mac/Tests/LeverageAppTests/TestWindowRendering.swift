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
    /// caller's wait can end even when Vision cannot get a dispatch worker.
    static func observations(
        in image: CGImage, languageCorrection: Bool = true, limit: TimeInterval = limit
    ) throws -> [VNRecognizedTextObservation]? {
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        let worker = Thread {
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["en-US"]
            request.usesLanguageCorrection = languageCorrection
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
                outcome.set(.success(request.results))
            } catch {
                outcome.set(.failure(error))
            }
            finished.signal()
        }
        worker.name = "Text recognition"
        worker.start()
        guard finished.wait(timeout: .now() + limit) == .success else { throw TimedOut(seconds: limit) }
        return try outcome.get()
    }

    /// What the recognition thread hands back; the semaphore orders the
    /// write before the read.
    private final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<[VNRecognizedTextObservation]?, any Error> = .success(nil)

        func set(_ value: Result<[VNRecognizedTextObservation]?, any Error>) {
            lock.withLock { result = value }
        }

        func get() throws -> [VNRecognizedTextObservation]? {
            try lock.withLock { result }.get()
        }
    }
}
