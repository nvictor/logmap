import Foundation
import Testing

@testable import LogmapCore

let now = ISO8601DateFormatter().date(from: "2026-12-07T10:00:00Z")!

func payments() throws -> ValidatedScope {
    try scope([Matcher(label: "cluster", value: "prod-east"), Matcher(label: "namespace", op: .regex, value: "pay.+")])
        .validated(for: AppInfo.dialect)
}

/// What `gcx logs metrics -o json` prints for an instant query.
let volumeFixture = #"""
    {"status":"success","data":{"resultType":"vector","result":[
      {"metric":{"service_name":"api","namespace":"payments","detected_level":"info"},"value":[1796637600,"900"]},
      {"metric":{"service_name":"api","namespace":"payments","detected_level":"ERROR"},"value":[1796637600,"100"]},
      {"metric":{"service_name":"api","namespace":"checkout","detected_level":"info"},"value":[1796637600,"50"]},
      {"metric":{"service_name":"worker","namespace":"payments"},"value":[1796637600,"400"]},
      {"metric":{"service_name":"ledger","namespace":"payments","detected_level":"warn"},"values":[[1796637500,"1"],[1796637600,"30"]]},
      {"metric":{"service_name":"ledger","namespace":"payments"},"value":[1796637600,70]}
    ]}}
    """#

@Suite struct LogQueryTests {
    @Test func volumeQueryCarriesTheWholeScope() throws {
        let scope = try payments()
        let expression = try LogCommands.volumeExpression(scope, MapSettings())
        #expect(
            expression
                == #"sum by (service_name, namespace, detected_level) (count_over_time({cluster="prod-east", namespace=~"pay.+"} [15m]))"#)
        let arguments = try LogCommands.volume(scope, MapSettings()).arguments
        #expect(arguments == ["--agent", "logs", "metrics", "-d", "ds-1", "--expr", expression, "--context", "prod", "-o", "json"])
    }

    @Test func windowsAndParsersChangeTheExpression() throws {
        var settings = MapSettings()
        settings.window = .hour
        settings.grouping = []
        settings.severityField = "level"
        settings.severitySource = .json
        #expect(
            try LogCommands.volumeExpression(try payments(), settings)
                == #"sum by (service_name, level) (count_over_time({cluster="prod-east", namespace=~"pay.+"} | json level="level" [60m]))"#)
        settings.severitySource = .logfmt
        #expect(try LogCommands.volumeExpression(try payments(), settings).contains(#"| logfmt level="level" [60m]"#))
        #expect(TimeWindow.allCases.map(\.duration) == ["5m", "15m", "30m", "60m"])
    }

    @Test func unsafeLabelNamesNeverReachAQuery() throws {
        var settings = MapSettings()
        settings.serviceLabel = "service_name) (count_over_time({a=\"b\"}[1h])) or sum by (x"
        #expect(throws: LogQueryError.self) { try LogCommands.volume(try payments(), settings) }
        settings = MapSettings()
        settings.grouping = ["name space"]
        #expect(throws: LogQueryError.invalidLabel("name space")) { try LogCommands.volumeExpression(try payments(), settings) }
        settings = MapSettings()
        settings.severityField = ""
        #expect(throws: LogQueryError.self) { try LogCommands.volumeExpression(try payments(), settings) }
    }

    @Test func inspectionKeepsScopeAndEntityIdentity() throws {
        let scope = try payments()
        let settings = MapSettings()
        let service = ServiceStats(id: "x", name: #"api "v2""#, group: ["payments"], total: 1, errors: 0, warnings: 0, unclassified: 0, levels: [:])
        #expect(
            try LogCommands.entriesExpression(scope, settings, service: service, filter: .all)
                == #"{cluster="prod-east", namespace=~"pay.+", service_name="api \"v2\"", namespace="payments"}"#)
        var custom = settings
        custom.errorValues = ["error", "E.R"]
        #expect(
            try LogCommands.entriesExpression(scope, custom, service: service, filter: .errors)
                .hasSuffix(#"| detected_level=~"(?i)(error|E\\.R)""#))
        let arguments = try LogCommands.entries(scope, settings, service: service, filter: .warnings).arguments
        #expect(arguments[1...2] == ["logs", "query"])
        #expect(arguments.contains("--limit") && arguments[arguments.firstIndex(of: "--limit")! + 1] == "50")
        #expect(arguments[arguments.firstIndex(of: "--since")! + 1] == "15m")
        #expect(arguments.suffix(4) == ["--context", "prod", "-o", "json"])
    }

    @Test func labelDiscoveryIsScoped() throws {
        let arguments = try LogCommands.labels(try payments()).arguments
        #expect(arguments[arguments.firstIndex(of: "--query")! + 1] == #"{cluster="prod-east", namespace=~"pay.+"}"#)
    }

    @Test func loaderOnlySendsScopedCommands() async throws {
        let runner = MockRunner { arguments in
            let json = arguments.contains("labels") ? #"{"status":"success","data":["namespace","pod","__stream_shard__"]}"# : volumeFixture
            return GCXResult(exitCode: 0, stdout: Data(json.utf8))
        }
        let snapshot = try await Loader.load(gcx: gcx(runner), scope: try payments(), settings: MapSettings(), now: now)
        #expect(runner.calls.count == 2)
        for call in runner.calls {
            #expect(call.contains { $0.contains(#"{cluster="prod-east", namespace=~"pay.+"}"#) })
            #expect(call.contains("ds-1") && call.contains("prod"))
        }
        #expect(snapshot.services.count == 4)
        #expect(snapshot.groupingCandidates == ["namespace", "pod"])
        #expect(snapshot.scopeKey == (try payments()).key)
    }

    @Test func failuresAreErrorsNotEmptyMaps() async throws {
        let failing = gcx(MockRunner { arguments in
            arguments.contains("labels")
                ? GCXResult(exitCode: 0, stdout: Data(#"{"data":[]}"#.utf8))
                : ErrorTests.failure("Invalid query", details: "parse error")
        })
        await #expect(throws: GCXError.invalidQuery("parse error\nRun `gcx login`")) {
            try await Loader.load(gcx: failing, scope: try payments(), settings: MapSettings(), now: now)
        }
        let garbage = gcx(MockRunner(json: #"{"status":"success"}"#))
        await #expect(throws: GCXError.self) { try await garbage.logVolume(try payments(), MapSettings()) }
    }
}

@Suite struct LogModelTests {
    func services() throws -> [ServiceStats] {
        struct Response: Decodable {
            struct Body: Decodable { var result: [LogSeries] }
            var data: Body
        }
        let series = try JSONDecoder().decode(Response.self, from: Data(volumeFixture.utf8)).data.result
        return Snapshot.aggregate(series, settings: MapSettings())
    }

    @Test func aggregatesBySeverityWithCompositeIdentity() throws {
        let services = try services()
        #expect(services.count == 4)
        let api = services.first { $0.name == "api" && $0.group == ["payments"] }!
        #expect(api.total == 1000 && api.errors == 100 && api.errorShare == 0.1)
        // Same service name in another namespace is another tile.
        let other = services.first { $0.name == "api" && $0.group == ["checkout"] }!
        #expect(other.total == 50 && other.id != api.id)
        // A service with severities but no error series has zero errors. That is known, not missing.
        #expect(other.errorShare == 0)
    }

    @Test func missingSeverityIsUnknownNotZero() throws {
        let services = try services()
        let worker = services.first { $0.name == "worker" }!
        #expect(worker.total == 400 && !worker.severityKnown)
        #expect(worker.errorShare == nil && worker.warningShare == nil)
        #expect(TreeBuilder.score(worker, MapSettings(), largest: 1000).value == nil)
        // Partly classified: shares are over all lines, and the reader is told.
        let ledger = services.first { $0.name == "ledger" }!
        #expect(ledger.total == 100 && ledger.unclassified == 70 && ledger.warningShare == 0.3)
        let snapshot = Snapshot(services: services, window: .fifteen, labels: [], fetchedAt: now, scopeKey: "k")
        #expect(snapshot.notes(MapSettings()).count == 2)
    }

    @Test func treeGroupsAndScores() throws {
        let snapshot = Snapshot(services: try services(), window: .fifteen, labels: [], fetchedAt: now, scopeKey: "k")
        var settings = MapSettings()
        let tree = TreeBuilder.build(snapshot, settings: settings, name: "Scope")
        #expect(tree.count == 4)
        #expect(tree.children.map(\.name) == ["payments", "checkout"])
        #expect(tree.children[0].children.map(\.name) == ["api", "worker", "ledger"])
        #expect(tree.children[0].score == 1)
        #expect(tree.children[0].children[0].detail == "1k lines · 10% errors")
        #expect(tree.criticalCount == 1)

        settings.mode = .volume
        let volume = TreeBuilder.build(snapshot, settings: settings, name: "Scope")
        #expect(volume.leaves().allSatisfy { $0.score != nil })
        #expect(volume.leaves().map(\.id) == tree.leaves().map(\.id))

        settings.mode = .warnings
        #expect(TreeBuilder.build(snapshot, settings: settings, name: "Scope").find(tree.children[0].children[2].id)?.score == 1)
    }

    @Test func decodesLogEntriesAsABoundedSample() async throws {
        let json = #"""
            {"status":"success","data":{"resultType":"streams","result":[
              {"stream":{"service_name":"api"},"values":[
                {"timestamp":"1796637600000000000","line":"older","structuredMetadata":{"detected_level":"error"}},
                {"timestamp":"1796637660000000000","line":"\u001b[31mnewer\u001b[0m","parsed":{"detected_level":"fatal"}}
              ]}
            ]}}
            """#
        var settings = MapSettings()
        settings.sampleLimit = 1
        let service = ServiceStats(id: "x", name: "api", group: ["payments"], total: 1, errors: 0, warnings: 0, unclassified: 0, levels: [:])
        let lines = try await gcx(MockRunner(json: json)).logEntries(try payments(), settings, service: service, filter: .errors)
        #expect(lines.map(\.line) == ["newer"])
        #expect(lines[0].level == "fatal")
        #expect(lines[0].date == Date(timeIntervalSince1970: 1_796_637_660))
    }

    @Test func removesTerminalSequences() {
        #expect(LogLine.plain("\u{1B}[1;31mERROR\u{1B}[0m boom\u{1B}[K") == "ERROR boom")
        #expect(LogLine.plain("\u{1B}[38;5;208mwarn\u{1B}[m") == "warn")
        #expect(LogLine.plain("\u{1B}]8;;https://x.example\u{07}link\u{1B}]8;;\u{1B}\\") == "link")
        #expect(LogLine.plain("\u{1B}(Bdone\u{1B}") == "done")
        #expect(LogLine.plain(#"{"msg":"\u001b[32mok\u001B[0m \x1b[1mb\033[0m"}"#) == #"{"msg":"ok b"}"#)
        let untouched = "[INFO] items[0] = 3m, path C:\\tmp\n\tat line 2"
        #expect(LogLine.plain(untouched) == untouched)
    }

    @Test func demoIsSelfConsistent() throws {
        let demo = Demo.snapshot(now: now)
        #expect(demo.services.count == 10)
        #expect(demo.service(demo.services[0].id) != nil)
        #expect((try? Demo.scope.validated(for: AppInfo.dialect)) != nil)
        #expect(demo.services.first { $0.name == "nightly-export" }?.severityKnown == false)
    }
}
