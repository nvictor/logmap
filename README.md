# Logmap

Loki log health at a glance.

Every service is a tile in a treemap. Size is how much it logs, color is how much of that is errors or warnings. Pick a scope, and Logmap shows which services in that scope look unhealthy in their logs.

- Answers one question: Which services within my operational scope show unhealthy logging behavior?
- Read-only. Logmap never changes anything in Grafana, Loki, or gcx.
- Uses the [gcx](https://github.com/grafana/gcx) CLI you already have. No separate login.

Requires macOS 15.5 or later, Apple Silicon, and gcx 1.7.x.

## Philosophy

- One screen, one question. Not a dashboard builder, not a query editor.
- Scope first. Nothing is queried until you pick a named scope, and every query carries it.
- Honest colors. Missing data is shown as unknown, never as healthy.
- The map shows where to look. Grafana is where you investigate.

## Reading the map

- **Tile**: one service (the value of the service label you choose, default `service_name`).
- **Size**: log lines in the time window.
- **Color**: depends on the mode.
  - **Errors**: share of error lines.
  - **Warnings**: share of warning lines.
  - **Volume**: log lines, to find noisy services.
- **Gray**: unknown. See below.
- Group tiles by any label found in the data. Click a group to zoom in.
- Click a tile to inspect its counts per severity, and a bounded sample of recent log lines (capped).
- The toolbar shows the scope, how fresh the data is, and whether it is stale, partial, or failed.

## What unknown means

- Lines with no severity, or an unmapped value, are `unknown`. They are never counted as healthy.
- A service whose lines are all `unknown` has no error or warning color.
- Rates are shares of the lines that have a known severity. The unknown share is shown next to them.

## Prerequisites

- Install [gcx](https://github.com/grafana/gcx), then log in:

```bash
gcx login
```

- Logmap finds gcx on your `PATH`, in Homebrew, and in `~/.local/bin`. Set another path in Settings, General.
- Logmap reuses your gcx contexts. It never reads or stores gcx credentials and never switches the current context.
- When a session expires, the app says so. Run `gcx login --context <name>` and refresh.

## Scopes

- A scope is a name, a gcx context, a Loki datasource, and at least one matcher, for example `namespace = "payments"`.
- Create scopes in Settings, Scopes. They are saved in `~/Library/Application Support/Logmap/scopes.json`.
- Import or export them as JSON from the ⋯ button. [Write a JSON import file](docs/import-file.md) to create or edit scopes outside the app.
- Rules the app enforces below the UI:
  - No scope, no query.
  - Every call passes `--context` and the datasource explicitly.
  - Every query includes all scope matchers. They cannot be removed or overridden by settings.
  - Empty scopes and match-everything matchers (such as `=~ ".*"`) are rejected.
  - Matcher values are escaped.
  - Changing scope cancels running queries and discards late results. Cached data is kept per scope.

## How it queries

- One server-side LogQL aggregation, `sum by (<service>, <grouping>, <severity>) (count_over_time({<scope>}[<window>]))` through `gcx logs metrics`. Raw lines are only fetched for the inspected service, through `gcx logs query` with a limit.
- Only a fixed list of read-only gcx commands can run. The UI cannot run arbitrary gcx commands.
- Configurable in Settings, Mapping: service label, severity label (stream label or structured metadata such as `detected_level`), severity values, grouping labels, time window (5, 15, 30, 60 minutes, default 15).
- Settings, General has a diagnostics list of recent gcx calls with secrets redacted.

## Limitations

- The LogQL query and gcx output shape have not been checked against a live Loki. No authenticated gcx context was available during development.
- Grouping by a structured metadata field depends on the Loki version.
- Very high label cardinality makes the aggregation slow or rejected by Loki. The app reports the error and does not fall back to downloading logs.
- The app is not sandboxed, because it has to run gcx.

## Try it without Grafana

```bash
open -a Logmap --args --demo
```

Demo mode shows synthetic data and does not run gcx.

## Development

```bash
cd LogmapCore && swift test
```

```bash
xcodebuild -project Logmap/Logmap.xcodeproj -scheme Logmap -configuration Debug build
```

- Tests use a mocked gcx runner and synthetic fixtures. They need no Grafana access.
- Scope enforcement is tested on the exact gcx arguments and query expressions.

## Layout

- `LogmapCore/Sources/LogmapCore/GCX`: locating and running gcx, error classification, redaction.
- `LogmapCore/Sources/LogmapCore/Scope`: scopes, validation, escaping, storage.
- `LogmapCore/Sources/LogmapCore/Tree`: treemap layout and tree model.
- `LogmapCore/Sources/LogmapCore/Logs`: Loki queries, decoding, aggregation, color scores.
- `Logmap/Logmap`: SwiftUI app, state, treemap canvas, inspector, settings, Sparkle updater.

## Shared between Alertmap, Logmap, and Tracemap

The three apps copy these parts instead of sharing a framework. They are the candidates for a later extraction:

- `GCX` (runner, locator, errors, redaction, contexts and datasources).
- `Scope` (model, validation, store).
- `Tree` (treemap layout, tree node, formatting).
- App shell: `AppModel`, `MainView`, `TreemapCanvas`, `Palette`, `InspectorView`, `SettingsView`, `AppUpdater`.

## Releases

- `git tag v0.1.0 && git push origin v0.1.0` runs `.github/workflows/release.yml`.
- It signs, notarizes, and publishes a DMG and Sparkle appcast to `nvictor/macos-releases`.
