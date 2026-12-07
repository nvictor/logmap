import Foundation

public enum AppInfo {
    public static let name = "Logmap"
    public static let tagline = "Loki logs at a glance"
    /// What the tiles count.
    public static let noun = "service"
    public static let dialect = ScopeDialect.labels
    public static let datasourceType = "loki"
    public static let builtinDatasources: [GCXDatasource] = []
    public static let matcherHint = "namespace"
    public static let defaultRefresh = 60
}

public struct Legend: Sendable {
    public let low: String
    public let middle: String
    public let high: String
    /// What a gray tile means in this mode.
    public let unknown: String
}

public enum MapMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case errors, warnings, volume

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }

    public var legend: Legend {
        switch self {
        case .errors: Legend(low: "Few", middle: "Elevated", high: "High", unknown: "Severity unknown: no line carries the severity field")
        case .warnings: Legend(low: "Few", middle: "Elevated", high: "High", unknown: "Severity unknown: no line carries the severity field")
        case .volume: Legend(low: "Quiet", middle: "", high: "Busy", unknown: "")
        }
    }

    public var explanation: String {
        switch self {
        case .errors: "Color is the share of log lines at an error severity. Size is the number of log lines in the time window. Few error lines do not prove a service is healthy."
        case .warnings: "Color is the share of log lines at a warning severity. Size is the number of log lines in the time window."
        case .volume: "Color and size are both the number of log lines in the time window, compared with the busiest service. A busy service is not necessarily an anomaly."
        }
    }

    public var help: String {
        switch self {
        case .errors: "Find services whose logs are mostly errors."
        case .warnings: "Find services whose logs are mostly warnings."
        case .volume: "Find where logging activity concentrates."
        }
    }
}

public struct MapSettings: Codable, Equatable, Sendable {
    public var mode = MapMode.errors
    /// Labels that form the hierarchy, outermost first.
    public var grouping = ["namespace"]
    public var window = TimeWindow.fifteen
    /// The label that names a tile.
    public var serviceLabel = "service_name"
    public var severityField = "detected_level"
    public var severitySource = SeveritySource.label
    public var errorValues = ["error", "err", "fatal", "critical", "crit", "panic", "emerg", "alert"]
    public var warningValues = ["warn", "warning"]
    /// Share of lines where a tile turns elevated, then high.
    public var errorElevated = 0.01
    public var errorHigh = 0.05
    public var warningElevated = 0.05
    public var warningHigh = 0.25
    /// Most log lines the inspector fetches for one service.
    public var sampleLimit = 50

    public init() {}

    /// Everything that changes what the backend is asked. A change here drops the data on screen and loads again.
    public var queryKey: String {
        ([window.duration, serviceLabel, severityField, severitySource.rawValue] + grouping).joined(separator: "\u{1F}")
    }

    func isError(_ level: String) -> Bool { errorValues.contains { $0.caseInsensitiveCompare(level) == .orderedSame } }
    func isWarning(_ level: String) -> Bool { warningValues.contains { $0.caseInsensitiveCompare(level) == .orderedSame } }
}

/// One tile: a service inside its group, with line counts for one time window.
public struct ServiceStats: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    /// Values of the grouping labels, outermost first. Part of the identity, so equal names in two namespaces stay apart.
    public let group: [String]
    public var total: Double
    public var errors: Double
    public var warnings: Double
    /// Lines with no severity value at all.
    public var unclassified: Double
    /// Lines per severity value, as the backend reported them.
    public var levels: [String: Double]

    /// False when not a single line carried a severity. The error share is then unknown, not zero.
    public var severityKnown: Bool { total > 0 && unclassified < total }
    public var errorShare: Double? { severityKnown ? errors / total : nil }
    public var warningShare: Double? { severityKnown ? warnings / total : nil }
}

/// Everything one scoped refresh returned.
public struct Snapshot: Sendable {
    public let services: [ServiceStats]
    public let window: TimeWindow
    /// Label names found inside the scope. Empty when discovery is not available.
    public let labels: [String]
    public let fetchedAt: Date
    /// The scope the data belongs to. Data is never shown under another key.
    public let scopeKey: String

    public init(services: [ServiceStats], window: TimeWindow, labels: [String], fetchedAt: Date, scopeKey: String) {
        self.services = services
        self.window = window
        self.labels = labels
        self.fetchedAt = fetchedAt
        self.scopeKey = scopeKey
    }

    public var isEmpty: Bool { services.isEmpty }
    public var groupingCandidates: [String] { labels.filter { !$0.hasPrefix("__") } }

    public func service(_ id: String?) -> ServiceStats? { services.first { $0.id == id } }

    /// Things the reader must know to not misread the map.
    public func notes(_ settings: MapSettings) -> [String] {
        var notes: [String] = []
        let blind = services.filter { !$0.severityKnown }.count
        if blind > 0 {
            notes.append("\(Format.count(blind, "service")) with no \(settings.severityField) value on any line. Shown as unknown, not as error-free.")
        }
        let partial = services.filter { $0.severityKnown && $0.unclassified > 0 }.count
        if partial > 0 {
            notes.append("\(Format.count(partial, "service")) with some lines that carry no severity. Their shares are computed over all lines.")
        }
        let unnamed = services.filter { $0.name.isEmpty }.count
        if unnamed > 0 { notes.append("Some log lines have no \(settings.serviceLabel) label. They are grouped as one unnamed tile.") }
        return notes
    }

    /// Folds per-severity series into one entry per service.
    public static func aggregate(_ series: [LogSeries], settings: MapSettings) -> [ServiceStats] {
        var byID: [String: ServiceStats] = [:]
        for item in series where item.value > 0 {
            let name = item.labels[settings.serviceLabel] ?? ""
            let group = settings.grouping.map { item.labels[$0] ?? "" }
            let id = (zip(settings.grouping, group).map { "\($0)=\($1)" } + ["\(settings.serviceLabel)=\(name)"]).joined(separator: TreeBuilder.separator)
            var stats = byID[id] ?? ServiceStats(id: id, name: name, group: group, total: 0, errors: 0, warnings: 0, unclassified: 0, levels: [:])
            let level = item.labels[settings.severityField] ?? ""
            stats.total += item.value
            if level.isEmpty {
                stats.unclassified += item.value
            } else {
                stats.levels[level, default: 0] += item.value
                if settings.isError(level) { stats.errors += item.value }
                if settings.isWarning(level) { stats.warnings += item.value }
            }
            byID[id] = stats
        }
        return byID.values.sorted { $0.id < $1.id }
    }
}

public enum Loader {
    public static func load(gcx: GCX, scope: ValidatedScope, settings: MapSettings, now: Date = Date()) async throws -> Snapshot {
        // Label discovery is a convenience. The map does not depend on it.
        async let labels = try? gcx.logLabels(scope)
        let series = try await gcx.logVolume(scope, settings)
        return Snapshot(
            services: Snapshot.aggregate(series, settings: settings), window: settings.window, labels: await labels ?? [],
            fetchedAt: now, scopeKey: scope.key)
    }
}

public enum TreeBuilder {
    static let separator = "\u{1F}"

    public static func build(_ snapshot: Snapshot, settings: MapSettings, name: String) -> TreeNode {
        let largest = snapshot.services.map(\.total).max() ?? 0

        func leaf(_ service: ServiceStats) -> TreeNode {
            let score = score(service, settings, largest: largest)
            return TreeNode(
                id: service.id, name: service.name.isEmpty ? "(no \(settings.serviceLabel))" : service.name, kind: "Service",
                size: Score.tileSize(service.total, largest: largest), score: score.value, entityID: service.id,
                detail: "\(Format.count(Int(service.total), "line")) · \(score.text)",
                warningCount: Score.isMiddle(score.value) ? 1 : 0, criticalCount: Score.isTop(score.value) ? 1 : 0)
        }

        func level(_ services: [ServiceStats], depth: Int, prefix: String) -> [TreeNode] {
            guard depth < settings.grouping.count else { return services.map(leaf) }
            let label = settings.grouping[depth]
            return Dictionary(grouping: services) { $0.group[depth] }.map { value, members in
                let id = prefix + "\(label)=\(value)" + separator
                return TreeNode.group(
                    id: "group:" + id, name: value.isEmpty ? "(no \(label))" : value, kind: label.capitalized,
                    children: level(members, depth: depth + 1, prefix: id), noun: AppInfo.noun)
            }
        }
        // A snapshot taken under another grouping has the wrong shape. The model reloads in that case.
        let usable = snapshot.services.filter { $0.group.count == settings.grouping.count }
        return TreeNode.group(id: "root", name: name, kind: "Scope", children: level(usable, depth: 0, prefix: ""), noun: AppInfo.noun)
    }

    /// The color score of one tile and the words that go with it.
    public static func score(_ service: ServiceStats, _ settings: MapSettings, largest: Double) -> (value: Double?, text: String) {
        switch settings.mode {
        case .errors:
            guard let share = service.errorShare else { return (nil, "severity unknown") }
            return (Score.scaled(share, middle: settings.errorElevated, top: settings.errorHigh), "\(Format.percent(share)) errors")
        case .warnings:
            guard let share = service.warningShare else { return (nil, "severity unknown") }
            return (Score.scaled(share, middle: settings.warningElevated, top: settings.warningHigh), "\(Format.percent(share)) warnings")
        case .volume:
            return (Score.relative(service.total, largest: largest), "\(Format.number(service.total / settings.window.seconds * 60)) per minute")
        }
    }
}

/// Synthetic data for `--demo`, screenshots, and tests. No backend involved.
public enum Demo {
    public static let scope = Scope(
        name: "Demo", context: "demo", datasourceUID: "demo-loki", datasourceName: "Loki",
        matchers: [Matcher(label: "cluster", value: "demo")])

    public static func series() -> [LogSeries] {
        var series: [LogSeries] = []
        func add(_ service: String, _ namespace: String, _ counts: [String: Double]) {
            for (level, count) in counts {
                var labels = ["service_name": service, "namespace": namespace]
                if !level.isEmpty { labels["detected_level"] = level }
                series.append(LogSeries(labels: labels, value: count))
            }
        }
        add("api", "payments", ["info": 41_000, "warn": 1_900, "error": 3_600])
        add("ledger", "payments", ["info": 12_500, "warn": 300, "error": 40])
        add("fraud-check", "payments", ["info": 7_200, "debug": 18_000, "error": 310])
        add("web", "checkout", ["info": 64_000, "warn": 22_000, "error": 500])
        add("cart", "checkout", ["info": 9_800, "warn": 120])
        add("api", "checkout", ["info": 15_300, "error": 95, "fatal": 4])
        add("nightly-export", "batch", ["": 5_400])
        add("reconciler", "batch", ["info": 2_100, "error": 700, "": 600])
        add("ingress-nginx", "kube-system", ["info": 88_000, "warn": 900, "error": 260])
        add("coredns", "kube-system", ["info": 3_300])
        return series
    }

    public static func snapshot(settings: MapSettings = MapSettings(), now: Date = Date()) -> Snapshot {
        Snapshot(
            services: Snapshot.aggregate(series(), settings: settings), window: settings.window,
            labels: ["cluster", "namespace", "service_name", "container", "pod"], fetchedAt: now, scopeKey: scope.key)
    }

    public static func lines(_ service: ServiceStats, filter: LogFilter, now: Date = Date()) -> [LogLine] {
        let level = filter == .warnings ? "warn" : (filter == .errors ? "error" : "info")
        return (0..<12).map { index in
            LogLine(
                id: index, date: now.addingTimeInterval(Double(-index) * 37),
                line: "level=\(level) msg=\"\(filter == .all ? "handled request" : "upstream call failed")\" service=\(service.name) attempt=\(index + 1) duration=\(120 + index * 31)ms",
                level: level, labels: ["service_name": service.name])
        }
    }
}
