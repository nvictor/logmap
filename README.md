# Logmap

Loki log health at a glance.

Every service is a tile in a treemap. Tile size shows how much it logs. Color shows the share of errors or warnings, or the total log volume.

![Logmap showing services by log error rate](docs/demo.png)

- Group services by label and inspect a sample of recent log lines.
- Read-only. Logmap uses your existing [gcx](https://github.com/grafana/gcx) context.

Requires macOS 15.5 or later, Apple Silicon, and gcx 1.7.x.
