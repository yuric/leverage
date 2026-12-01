import Foundation

/// What a failed request to a provider's API is judged from (ADR 0022,
/// PRD FR-067): the status, the provider's allowed response headers, and the
/// two error fields `error.code` and `error.type`, each at most
/// `fieldByteLimit` bytes. It holds no other byte of the reply and never the
/// token. A value over the bound is not kept, so it can match no rule. Like
/// `ToolRunRecord`, it is held in memory only and never logged, written or
/// sent: it is not `Codable`, and printing, dumping or interpolating it
/// shows the status and sizes only.
public struct HTTPReplyRecord: Equatable, Sendable {
    /// The most bytes of one error field or header value it keeps.
    public static let fieldByteLimit = 64

    public let status: Int
    /// The allowed response headers the reply had, by lowercase name.
    public let headers: [String: String]
    /// The reply's `error.code`; a whole number is kept as its decimal text.
    public let errorCode: String?
    /// The reply's `error.type`.
    public let errorType: String?

    /// A record of `status`, the headers named in `allowedHeaders` (by any
    /// case), and the error fields, each kept only within the bound.
    public init(
        status: Int, headers: [String: String], allowedHeaders: [String], errorCode: String?, errorType: String?
    ) {
        let allowed = Set(allowedHeaders.map { $0.lowercased() })
        var kept: [String: String] = [:]
        for (name, value) in headers {
            let name = name.lowercased()
            guard allowed.contains(name), let value = Self.bounded(value) else { continue }
            kept[name] = value
        }
        self.status = status
        self.headers = kept
        self.errorCode = errorCode.flatMap(Self.bounded)
        self.errorType = errorType.flatMap(Self.bounded)
    }

    /// The record of `response`, a reply to a request for a token of
    /// `provider`: its descriptor's allowed response headers, and the error
    /// fields of a JSON body shaped `{"error": {"code": …, "type": …}}`.
    /// TODO(ADR 0022 step 12b): each wire family's adapter extracts its own
    /// error fields; until one exists, this reads the shape the
    /// `openai_chat` and `anthropic_messages` replies share.
    public init(_ response: ProviderHTTP.Response, provider: Provider) {
        let error = (try? JSONDecoder().decode(JSONValue.self, from: response.body))?["error"]
        self.init(
            status: response.status, headers: response.headers,
            allowedHeaders: provider.descriptor.api?.responseHeaders.value ?? [],
            errorCode: Self.field(error?["code"]), errorType: Self.field(error?["type"]))
    }

    /// A string, or a whole number as its decimal text; nil for anything else.
    private static func field(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue { return text }
        return value?.intValue.map(String.init)
    }

    private static func bounded(_ value: String) -> String? {
        value.utf8.count <= fieldByteLimit ? value : nil
    }
}

extension HTTPReplyRecord: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "HTTPReplyRecord(status: \(status), headers: \(headers.count), "
            + "errorCode: \(errorCode?.utf8.count ?? 0) bytes, errorType: \(errorType?.utf8.count ?? 0) bytes)"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "status": status,
            "headerCount": headers.count,
            "errorCodeBytes": errorCode?.utf8.count ?? 0,
            "errorTypeBytes": errorType?.utf8.count ?? 0,
        ])
    }
}

/// What a detector reads of a run that failed (ADR 0022): the record of a
/// command-line tool's run, or the bounded record of a failed request to a
/// provider's API. Printing it shows only what its record shows.
public enum RunEvidence: Equatable, Sendable {
    case process(ToolRunRecord)
    case http(HTTPReplyRecord)
}

extension RunEvidence: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .process(let record): record.description
        case .http(let record): record.description
        }
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        switch self {
        case .process(let record): record.customMirror
        case .http(let record): record.customMirror
        }
    }
}
