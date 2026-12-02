import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing
import Vision

@testable import LeverageApp

/// The Analytics section and its task list draw in each state, in light and
/// dark, and say what FR-155 to FR-169 ask. The section is a native scroll
/// view, which ImageRenderer omits, so it is drawn in an offscreen hosting
/// view and read back with text recognition. Clicks need a person.
@MainActor
@Suite("Analytics render")
struct AnalyticsRenderTests {
    private typealias F = AnalyticsFixtures

    private func picture(_ view: some View, width: CGFloat, height: CGFloat) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame.size = NSSize(width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// The text a reader sees in the light appearance, after checking that
    /// the dark appearance draws too.
    private func text(of view: some View, width: CGFloat = 900, height: CGFloat = 640) throws -> String {
        let dark = try picture(
            view.environment(\.colorScheme, .dark).background(Tokens.Palette.backdropBase), width: width, height: height)
        #expect(drawsSomething(dark))
        let light = try picture(view.environment(\.colorScheme, .light).background(.white), width: width, height: height)
        #expect(drawsSomething(light))
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try #require(light.cgImage)).perform([request])
        return try #require(request.results).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func drawsSomething(_ bitmap: NSBitmapImageRep) -> Bool {
        guard let data = bitmap.bitmapData else { return false }
        let pixel = max(1, bitmap.bitsPerPixel / 8)
        for row in 0..<bitmap.pixelsHigh {
            let line = data + row * bitmap.bytesPerRow
            for column in 0..<bitmap.pixelsWide {
                let at = line + column * pixel
                for byte in 0..<pixel where at[byte] != data[byte] { return true }
            }
        }
        return false
    }

    /// Whether every phrase shows, ignoring case and runs of spaces, which
    /// text recognition reads loosely.
    private func shows(_ text: String, _ phrases: [String]) -> Bool {
        let seen = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let missing = phrases.filter { !seen.contains($0.lowercased()) }
        if !missing.isEmpty { Issue.record("not seen: \(missing) in \(text)") }
        return missing.isEmpty
    }

    private func model(_ figures: Analytics? = nil, failing: (any Error)? = nil) async throws -> AnalyticsModel {
        let owner = FakeOwnerAPI()
        let answer = try figures ?? F.figures(F.edges)
        owner.script {
            $0.analytics = { _, _, _ in
                if let failing { throw failing }
                return answer
            }
        }
        let model = AnalyticsModel(api: owner, timeZone: F.losAngeles, locale: F.usEnglish)
        await model.load()
        return model
    }

    @Test("the top row shows the period, the project, the time of the read and Refresh, above the summary")
    func topRow() async throws {
        let model = try await model()
        let text = try text(of: AnalyticsContent(model: model), height: 420)
        #expect(shows(text, [
            "Analytics", "Last 7 days", "All projects", "Read at", "Refresh", "Tasks Done", "Median time to Done",
            "Done at the first review", "Reported spend", "$0.42 reported",
        ]))
    }

    @Test("every card draws, with dashes, Removed, Content deleted, No ceiling set and Not recorded before")
    func everyCard() async throws {
        let model = try await model()
        let figures = try #require(model.figures)
        // One picture per card: text recognition reads a very tall picture loosely.
        var text = ""
        for card in figures.cards {
            let height = CGFloat(160 + 22 * card.lines.count + 30 * card.groups.count + (card.chart == nil ? 0 : 150))
            let seen = try self.text(of: AnalyticsCardView(card: card, perform: { _ in }), height: height)
            #expect(shows(seen, [card.title]))
            text += seen + "\n"
        }
        #expect(shows(text, [
            "Waiting for an agent to start", "Removed", "Content deleted", "No ceiling set",
            "Runs on a login report tokens, not spend", "Reported spend by day", "90th percentile",
            // The chip is small and toned, which text recognition reads loosely ("Not recordod hofore").
            "Not record",
        ]))
        // The whole section draws in both appearances with every card in it.
        _ = try self.text(of: AnalyticsContent(model: model), height: 2400)
    }

    @Test("the section draws while loading, when the read failed, signed out, and for an empty period")
    func otherStates() async throws {
        let loading = AnalyticsModel(api: FakeOwnerAPI())
        #expect(shows(try text(of: AnalyticsContent(model: loading), height: 300), ["Loading the figures"]))

        let failed = try await model(failing: URLError(.timedOut))
        #expect(shows(try text(of: AnalyticsContent(model: failed), height: 300), ["Can't reach Leverage", "Try again"]))

        let signedOut = try await model(failing: TransportError(code: .unauthenticated, message: "x"))
        #expect(shows(try text(of: AnalyticsContent(model: signedOut), height: 300), ["Your sign-in ended"]))

        let empty = try await model(F.figures([
            F.Change("throughput", "added", to: ["total": 0, "by_owner": 0, "from_gallery": 0, "by_agent": 0]),
            F.Change("throughput", "ready", to: 0), F.Change("throughput", "done", to: 0),
            F.Change("time", "total_seconds", to: 0), F.Change("time", "ideas_seconds", to: 0),
            F.Change("spend", "tokens", to: 0), F.Change("work_in_progress", "tasks", to: 0),
            F.Change("reviews", "passed", to: 0), F.Change("reviews", "failed", to: 0),
        ]))
        #expect(shows(try text(of: AnalyticsContent(model: empty), height: 400), ["Nothing happened in this period yet"]))
    }

    @Test("the project picker lists the projects and No project")
    func projectPicker() async throws {
        let model = try await model()
        await model.choose(project: .none)
        #expect(shows(try text(of: AnalyticsContent(model: model), height: 200), ["No project"]))
    }

    @Test("the tasks behind a figure list each task with its state and measure; loading, empty and failed draw")
    func taskList() async throws {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.analytics = { _, _, _ in try F.figures() }
            $0.analyticsTasks = { _, _, _, _, _ in try F.taskList() }
        }
        let model = AnalyticsModel(api: owner, timeZone: F.losAngeles, locale: F.usEnglish)
        await model.show(AnalyticsDrill(.stepKind, "build", title: "Building"))
        let list = try #require(model.list)
        let text = try text(of: AnalyticsTaskListSheet(list: list, open: { _ in }, close: {}), width: 480, height: 460)
        #expect(shows(text, ["Building", "1 task", "Made-up task", "Done", "1 hour 30 minutes", "Close"]))

        let drill = AnalyticsDrill(.done, title: "Done")
        for state in [AnalyticsModel.TaskList.State.loading, .failed(.cannotReach), .loaded] {
            let sheet = AnalyticsTaskListSheet(
                list: AnalyticsModel.TaskList(drill: drill, state: state), open: { _ in }, close: {})
            let words = try self.text(of: sheet, width: 480, height: 460)
            switch state {
            case .loading: #expect(shows(words, ["Loading the tasks"]))
            case .failed: #expect(shows(words, ["Can't reach Leverage"]))
            case .loaded: #expect(shows(words, ["No tasks."]))
            }
        }
    }
}
