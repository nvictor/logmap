import LogmapCore
import SwiftUI

/// Everything that is about logs rather than about the map. The other files are the same in Alertmap and Tracemap.
enum AppText {
    static let emptyTitle = "No logs in this scope"
    static let emptyDetail =
        "Loki returned no log lines for this scope and time window. No logs does not mean no activity: the services may log elsewhere or under other labels."
}

/// The bounded time window every query uses.
struct ToolbarExtras: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Time Window", selection: $model.settings.window) {
            ForEach(TimeWindow.allCases) { Text($0.title).tag($0) }
        }
        .help("Time window: \(model.settings.window.title.lowercased())")
    }
}

struct MappingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Service label", text: $model.settings.serviceLabel)
            } header: {
                Text("Tiles")
            } footer: {
                Text("One tile per value of this label, inside each group. Tile size is the number of log lines in the time window.")
            }
            Section {
                Picker("Severity is a", selection: $model.settings.severitySource) {
                    ForEach(SeveritySource.allCases) { Text($0.title).tag($0) }
                }
                TextField("Severity field", text: $model.settings.severityField)
                ListField(title: "Error values", values: $model.settings.errorValues)
                ListField(title: "Warning values", values: $model.settings.warningValues)
            } header: {
                Text("Severity")
            } footer: {
                Text("Labels and structured metadata are cheap. JSON and logfmt fields are parsed by Loki on every refresh, which costs more. Lines without the field count as unknown, never as error-free.")
            }
            Section("Thresholds") {
                share("Errors elevated at", $model.settings.errorElevated, 0.005...model.settings.errorHigh)
                share("Errors high at", $model.settings.errorHigh, model.settings.errorElevated...1)
                share("Warnings elevated at", $model.settings.warningElevated, 0.005...model.settings.warningHigh)
                share("Warnings high at", $model.settings.warningHigh, model.settings.warningElevated...1)
            }
            Section("Inspection") {
                Stepper(value: $model.settings.sampleLimit, in: 10...200, step: 10) {
                    LabeledContent("Log lines per request", value: "\(model.settings.sampleLimit)")
                }
            }
        }
    }

    private func share(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        Stepper(value: value, in: range, step: 0.005) {
            LabeledContent(title, value: String(format: "%.1f%%", value.wrappedValue * 100))
        }
    }
}

/// One service: counts for the window, the severity distribution, and a bounded sample of recent lines.
struct EntityDetail: View {
    @Environment(AppModel.self) private var model
    let entityID: String
    @State private var filter = LogFilter.errors
    @State private var lines: [LogLine] = []
    @State private var loading = false
    @State private var failure: String?

    var body: some View {
        if let snapshot = model.snapshot, let service = snapshot.service(entityID) {
            let settings = model.settings
            Form {
                Section {
                    LabeledContent("Log lines", value: Format.number(service.total))
                    if let share = service.errorShare {
                        LabeledContent("Errors", value: "\(Format.number(service.errors)) · \(Format.percent(share))")
                    } else {
                        LabeledContent("Errors", value: "Unknown")
                    }
                    if let share = service.warningShare {
                        LabeledContent("Warnings", value: "\(Format.number(service.warnings)) · \(Format.percent(share))")
                    } else {
                        LabeledContent("Warnings", value: "Unknown")
                    }
                    if !service.severityKnown {
                        Label("No line carries \(settings.severityField), so errors cannot be told apart. Check the severity mapping in Settings.", systemImage: "questionmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    EntityHeader(title: service.name.isEmpty ? "(no \(settings.serviceLabel))" : service.name, subtitle: "Service · \(snapshot.window.title.lowercased())")
                }

                Section("Severity") {
                    ForEach(service.levels.sorted { $0.value > $1.value }, id: \.key) { level, count in
                        LabeledContent(level, value: "\(Format.number(count)) · \(Format.percent(count / service.total))")
                    }
                    if service.unclassified > 0 {
                        LabeledContent("No severity", value: "\(Format.number(service.unclassified)) · \(Format.percent(service.unclassified / service.total))")
                    }
                }

                Section("Labels") {
                    LabeledContent(settings.serviceLabel, value: service.name.isEmpty ? "(none)" : service.name)
                    ForEach(Array(zip(settings.grouping, service.group)), id: \.0) { label, value in
                        LabeledContent(label, value: value.isEmpty ? "(none)" : value)
                    }
                }

                Section {
                    Picker("Show", selection: $filter) {
                        ForEach(LogFilter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if let failure {
                        Label(failure, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    } else if lines.isEmpty {
                        Text("No matching lines in this window.").foregroundStyle(.secondary)
                    }
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                if let date = line.date { Text(date.formatted(date: .omitted, time: .standard)) }
                                if let level = line.level { Text(level) }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            Text(line.line).font(.caption.monospaced()).lineLimit(6).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("Recent Lines")
                } footer: {
                    // A sample is not a count. Say so whenever the limit was reached.
                    if lines.count >= settings.sampleLimit {
                        Text("Limited to the \(settings.sampleLimit) most recent lines. Counts above come from the full window.")
                    } else {
                        Text("A sample of recent lines, fetched only for this service.")
                    }
                }
            }
            .task(id: "\(entityID)|\(filter.rawValue)|\(snapshot.fetchedAt.timeIntervalSince1970)") { await load(service) }
        } else {
            ContentUnavailableView("No longer reported", systemImage: "text.page.slash")
        }
    }

    private func load(_ service: ServiceStats) async {
        failure = nil
        if model.demo {
            lines = Demo.lines(service, filter: filter)
            return
        }
        // No valid scope, no query.
        guard let scope = model.validScope else { return }
        loading = lines.isEmpty
        defer { loading = false }
        do {
            let fetched = try await model.gcx.logEntries(scope, model.settings, service: service, filter: filter)
            guard !Task.isCancelled, scope.key == model.validScope?.key else { return }
            lines = fetched
        } catch is CancellationError {
        } catch {
            lines = []
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
