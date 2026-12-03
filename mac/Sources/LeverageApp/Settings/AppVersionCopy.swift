import Foundation
import SwiftUI

/// The app's version as the Settings window shows it (FR-198).
enum AppVersionCopy: OwnerFacingCopy {
    case version, build

    var text: String {
        switch self {
        case .version: "Version"
        case .build: "build"
        }
    }

    /// The version and, when it differs, the build number, read from the
    /// bundle's info dictionary: "Version 0.1.0 (138)". Nil without a marketing
    /// version, as in `swift run` and the tests.
    static func line(from info: [String: Any]?) -> String? {
        guard let (prefix, build) = parts(from: info) else { return nil }
        return build.map { "\(prefix) (\($0))" } ?? prefix
    }

    /// The same facts for VoiceOver: "Version 0.1.0, build 138".
    static func spokenLine(from info: [String: Any]?) -> String? {
        guard let (prefix, build) = parts(from: info) else { return nil }
        return build.map { "\(prefix), \(Self.build.text) \($0)" } ?? prefix
    }

    private static func parts(from info: [String: Any]?) -> (prefix: String, build: String?)? {
        guard let version = value("CFBundleShortVersionString", in: info) else { return nil }
        let build = value("CFBundleVersion", in: info)
        return ("\(Self.version.text) \(version)", build == version ? nil : build)
    }

    private static func value(_ key: String, in info: [String: Any]?) -> String? {
        guard let text = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

struct AppVersionView: View {
    var info: [String: Any]? = Bundle.main.infoDictionary

    var body: some View {
        if let line = AppVersionCopy.line(from: info) {
            Text(line)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 12)
                .accessibilityLabel(AppVersionCopy.spokenLine(from: info) ?? line)
        }
    }
}
