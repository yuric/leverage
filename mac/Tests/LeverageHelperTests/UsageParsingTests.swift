import Foundation
import Testing
@testable import LeverageHelper

struct UsageParsingTests {
    @Test("ISO 8601 parsing handles Z, fractional seconds, and timezone offsets")
    func iso8601Formats() {
        let base = UsageParsing.parseISO8601("2026-12-14T05:59:59Z")
        #expect(base != nil)
        #expect(UsageParsing.parseISO8601("2026-12-14T05:59:59+00:00") == base)
        #expect(UsageParsing.parseISO8601("2026-12-14T00:59:59-05:00") == base)
        #expect(UsageParsing.parseISO8601("2026-12-14T11:29:59+05:30") == base)
        #expect(UsageParsing.parseISO8601("2026-12-14T05:59:59+0000") == base)
        #expect(UsageParsing.parseISO8601("2026-12-14T00:59:59-0500") == base)

        let micro = UsageParsing.parseISO8601("2026-12-14T05:59:59.779977+00:00")
        let microZ = UsageParsing.parseISO8601("2026-12-14T05:59:59.779977Z")
        let microOffset = UsageParsing.parseISO8601("2026-12-14T00:59:59.779977-05:00")
        #expect(micro != nil)
        #expect(micro == microZ)
        #expect(micro == microOffset)
        #expect(micro!.timeIntervalSince1970 > base!.timeIntervalSince1970)

        let nano = UsageParsing.parseISO8601("2026-12-07T10:30:34.123456789+00:00")
        #expect(nano != nil)
        #expect(UsageParsing.parseISO8601("2024-02-29T12:00:00Z") != nil)
    }

    @Test("ISO 8601 parsing rejects malformed dates, impossible calendar days, and year zero")
    func iso8601RejectsInvalid() {
        for invalid in [
            "",
            "   ",
            "not-a-date",
            "2026-12-14",
            "2026-12-14T05:59:59",
            "2026-12-14T05:59:59.",
            "2026-12-14T25:00:00Z",
            "2026-12-14T05:59:59+25:00",
            "2026-02-29T00:00:00Z",
            "2026-02-30T00:00:00Z",
            "2026-04-31T00:00:00Z",
            "0000-01-01T00:00:00Z",
        ] {
            #expect(UsageParsing.parseISO8601(invalid) == nil, "\(invalid)")
        }
    }

    @Test("percentage clamping rounds to 0.1, clamps overage to 100, and rejects invalid numbers")
    func percentClamping() {
        #expect(UsageParsing.clampedPercent(0) == 0)
        #expect(UsageParsing.clampedPercent(22.44) == 22.4)
        #expect(UsageParsing.clampedPercent(22.46) == 22.5)
        #expect(UsageParsing.clampedPercent(100) == 100)
        #expect(UsageParsing.clampedPercent(145.7) == 100)
        #expect(UsageParsing.clampedPercent(-0.1) == nil)
        #expect(UsageParsing.clampedPercent(.nan) == nil)
        #expect(UsageParsing.clampedPercent(.infinity) == nil)
        #expect(UsageParsing.clampedPercent(-.infinity) == nil)
    }

    @Test("label sanitization redacts secrets/emails, trims controls, and bounds Unicode scalars to 80")
    func labelSanitization() {
        let email = UsageParsing.sanitizeLabel("  person@example.invalid \n model ", fallback: "Fallback")
        #expect(email == "[email removed] model")

        let empty = UsageParsing.sanitizeLabel(" \n\t ", fallback: "Week, per model")
        #expect(empty == "Week, per model")

        let combining = String(repeating: "e\u{0301}", count: 60)
        let bounded = UsageParsing.sanitizeLabel(combining, fallback: "Fallback")
        #expect(bounded != nil)
        #expect(bounded!.unicodeScalars.count <= 80)

        let tagged = UsageParsing.taggedLabel(base: String(repeating: "a", count: 90), tag: "Weekly", fallback: "Quota")
        #expect(tagged.hasSuffix(" (Weekly)"))
        #expect(tagged.unicodeScalars.count <= 80)

        let homePath = UsageParsing.sanitizeLabel("Model /Users/made-up/work and /home/someone/proj", fallback: "Fallback")
        #expect(homePath == "Model /Users/[removed]/work and /home/[removed]/proj")

        let headers = UsageParsing.sanitizeLabel("x-api-key: rawSecret123 cookie: sid=abc", fallback: "Fallback")
        #expect(headers != nil)
        #expect(!headers!.contains("rawSecret123"))
        #expect(!headers!.contains("sid=abc"))

        let ansiAndNul = UsageParsing.sanitizeLabel("\u{001B}[31mSon\0net\u{001B}[0m", fallback: "Fallback")
        #expect(ansiAndNul == "Sonnet")

        let huge = String(repeating: "a", count: 30_000) + " tail"
        let boundedHuge = UsageParsing.sanitizeLabel(huge, fallback: "Fallback")
        #expect(boundedHuge?.unicodeScalars.count == 80)

        let hugeFallback = UsageParsing.sanitizeLabel("", fallback: String(repeating: "f", count: 100), maxScalars: 20)
        #expect(hugeFallback?.unicodeScalars.count == 20)
        #expect(UsageParsing.sanitizeLabel("", fallback: "Fallback", maxScalars: 0) == nil)
    }
}
