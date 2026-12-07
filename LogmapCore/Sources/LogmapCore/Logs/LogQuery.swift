import Foundation

public enum TimeWindow: Int, Codable, CaseIterable, Identifiable, Sendable {
    case five = 5, fifteen = 15, thirty = 30, hour = 60

    public var id: Int { rawValue }
    /// LogQL and gcx both accept this form.
    public var duration: String { "\(rawValue)m" }
    public var seconds: Double { Double(rawValue) * 60 }
    public var title: String { self == .hour ? "Last hour" : "Last \(rawValue) minutes" }
}

/// Where a log line's severity lives. Loki has no universal schema.
public enum SeveritySource: String, Codable, CaseIterable, Identifiable, Sendable {
    /// An indexed label or structured metadata such as `detected_level`. The cheapest: no parsing.
    case label
    /// A top-level JSON field, extracted at query time.
    case json
    /// A logfmt field, extracted at query time.
    case logfmt

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .label: "Label or structured metadata"
        case .json: "JSON field"
        case .logfmt: "Logfmt field"
        }
    }
}

public enum LogQueryError: Error, Equatable, LocalizedError {
    case invalidLabel(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLabel(let name): "\"\(name)\" is not a valid Loki label name"
        }
    }

    public var recoverySuggestion: String? { "Fix it in Settings, under Mapping. Label names use letters, digits, and underscores." }
}

public enum LogFilter: String, CaseIterable, Identifiable, Sendable {
    case errors, warnings, all

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
}

/// Builds every LogQL expression and gcx call Logmap can make. Each one starts from a validated scope.
public enum LogCommands {
    static func checked(_ label: String) throws -> String {
        guard label.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
            throw LogQueryError.invalidLabel(label)
        }
        return label
    }

    /// `{cluster="prod", namespace="payments"}` plus any extra equality terms. Scope matchers always come first.
    static func selector(_ scope: ValidatedScope, extra: [(label: String, value: String)] = []) throws -> String {
        let terms = try scope.labelMatchers + extra.map { "\(try checked($0.label))=\(ValidatedScope.quote($0.value))" }
        return "{" + terms.joined(separator: ", ") + "}"
    }

    /// The parser stage that makes the severity field a label, when it is not one already.
    static func parser(_ settings: MapSettings) throws -> String {
        let field = try checked(settings.severityField)
        switch settings.severitySource {
        case .label: return ""
        case .json: return " | json \(field)=\"\(field)\""
        case .logfmt: return " | logfmt \(field)=\"\(field)\""
        }
    }

    /// One server-side aggregation: line counts per service, grouping label, and severity value.
    /// Totals, errors, and warnings all come from this single query, so they share the same time boundaries.
    public static func volumeExpression(_ scope: ValidatedScope, _ settings: MapSettings) throws -> String {
        let by = try ([settings.serviceLabel] + settings.grouping + [settings.severityField]).map(checked)
        return "sum by (\(by.joined(separator: ", "))) (count_over_time(\(try selector(scope))\(try parser(settings)) [\(settings.window.duration)]))"
    }

    public static func volume(_ scope: ValidatedScope, _ settings: MapSettings) throws -> GCXInvocation {
        // No time flags: gcx runs an instant query at "now". The window is the range inside the expression.
        GCXInvocation(
            ["logs", "metrics", "-d", scope.scope.datasourceUID, "--expr", try volumeExpression(scope, settings),
             "--context", scope.scope.context, "-o", "json"],
            summary: "logs metrics (volume by service, \(settings.window.duration))", timeout: 60)
    }

    /// Label names that exist inside the scope. Used to offer grouping choices.
    public static func labels(_ scope: ValidatedScope) throws -> GCXInvocation {
        GCXInvocation(
            ["logs", "labels", "-d", scope.scope.datasourceUID, "--query", try selector(scope), "--context", scope.scope.context, "-o", "json"],
            summary: "logs labels (scoped)", timeout: 30)
    }

    /// Recent lines of one service. The selector repeats the scope and pins the service and its group labels.
    public static func entriesExpression(
        _ scope: ValidatedScope, _ settings: MapSettings, service: ServiceStats, filter: LogFilter
    ) throws -> String {
        let identity = [(settings.serviceLabel, service.name)] + zip(settings.grouping, service.group).map { ($0, $1) }
        var expression = try selector(scope, extra: identity)
        let values =
            switch filter {
            case .errors: settings.errorValues
            case .warnings: settings.warningValues
            case .all: [String]()
            }
        if filter != .all {
            let pattern = values.map(NSRegularExpression.escapedPattern).joined(separator: "|")
            expression += "\(try parser(settings)) | \(try checked(settings.severityField))=~\(ValidatedScope.quote("(?i)(\(pattern))"))"
        }
        return expression
    }

    public static func entries(
        _ scope: ValidatedScope, _ settings: MapSettings, service: ServiceStats, filter: LogFilter
    ) throws -> GCXInvocation {
        GCXInvocation(
            ["logs", "query", "-d", scope.scope.datasourceUID, "--expr",
             try entriesExpression(scope, settings, service: service, filter: filter),
             "--since", settings.window.duration, "--limit", "\(settings.sampleLimit)", "--context", scope.scope.context, "-o", "json"],
            summary: "logs query (\(filter.rawValue) of one service, limit \(settings.sampleLimit))", timeout: 60)
    }
}

/// A number that Loki sends as a string, or the other way round.
private struct Loose: Decodable {
    let double: Double?
    let string: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Double.self) {
            double = value
            string = nil
        } else {
            string = try? container.decode(String.self)
            double = string.flatMap(Double.init)
        }
    }
}

/// One series of a LogQL metric query, reduced to its labels and its latest value.
public struct LogSeries: Decodable, Sendable, Equatable {
    public let labels: [String: String]
    public let value: Double

    public init(labels: [String: String], value: Double) {
        self.labels = labels
        self.value = value
    }

    enum CodingKeys: String, CodingKey { case metric, value, values }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        labels = try container.decodeIfPresent([String: String].self, forKey: .metric) ?? [:]
        // Instant queries carry `value`, range queries carry `values`. Either way the last sample counts.
        let instant = try container.decodeIfPresent([Loose].self, forKey: .value)
        let range = try container.decodeIfPresent([[Loose]].self, forKey: .values)
        guard let sample = instant ?? range?.last, sample.count == 2, let number = sample[1].double else {
            throw DecodingError.dataCorruptedError(forKey: .value, in: container, debugDescription: "series without a numeric sample")
        }
        value = number
    }
}

public struct LogLine: Sendable, Identifiable, Equatable {
    public let id: Int
    public let date: Date?
    public let line: String
    public let level: String?
    public let labels: [String: String]

    /// Color and cursor codes meant for a terminal. The app does not render them, so they are removed.
    /// Covers real escape characters and the same codes written out as text inside a line, such as `\u001b[31m`.
    private static let terminalSequences = [
        #"(?:\x1B\[|\x9B|\\(?:u001[bB]|x1[bB]|033)\[)[\x30-\x3F]*[\x20-\x2F]*[\x40-\x7E]"#,  // color, cursor
        #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#,  // window title, hyperlink
        #"\x1B(?:[\x20-\x2F]*[\x30-\x7E])?"#,  // any other escape
    ].joined(separator: "|")

    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: terminalSequences, with: "", options: .regularExpression)
    }
}

extension GCX {
    public func logVolume(_ scope: ValidatedScope, _ settings: MapSettings) async throws -> [LogSeries] {
        struct Response: Decodable {
            struct Body: Decodable { var result: [LogSeries] }
            var data: Body
        }
        return try Self.decode(Response.self, from: try await run(try LogCommands.volume(scope, settings))).data.result
    }

    public func logLabels(_ scope: ValidatedScope) async throws -> [String] {
        struct Response: Decodable { var data: [String]? }
        return try Self.decode(Response.self, from: try await run(try LogCommands.labels(scope))).data ?? []
    }

    /// A bounded sample of recent lines, newest first. Never a count.
    public func logEntries(
        _ scope: ValidatedScope, _ settings: MapSettings, service: ServiceStats, filter: LogFilter
    ) async throws -> [LogLine] {
        struct Entry: Decodable {
            var timestamp: String?
            var line: String?
            var structuredMetadata: [String: String]?
            var parsed: [String: String]?
        }
        struct Stream: Decodable {
            var stream: [String: String]?
            var values: [Entry]?
        }
        struct Response: Decodable {
            struct Body: Decodable { var result: [Stream]? }
            var data: Body
        }
        let data = try await run(try LogCommands.entries(scope, settings, service: service, filter: filter))
        var lines: [(date: Date?, line: String, level: String?, labels: [String: String])] = []
        for stream in try Self.decode(Response.self, from: data).data.result ?? [] {
            let labels = stream.stream ?? [:]
            for entry in stream.values ?? [] {
                // Timestamps are nanoseconds since the epoch, as text.
                let date = entry.timestamp.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1_000_000_000) }
                let level = entry.structuredMetadata?[settings.severityField] ?? entry.parsed?[settings.severityField] ?? labels[settings.severityField]
                lines.append((date, LogLine.plain(entry.line ?? ""), level, labels))
            }
        }
        lines.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return lines.prefix(settings.sampleLimit).enumerated().map {
            LogLine(id: $0.offset, date: $0.element.date, line: $0.element.line, level: $0.element.level, labels: $0.element.labels)
        }
    }
}
