# Changelog

All notable changes to otel.sh are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

Release process: add entries under `## [Unreleased]` as you work. To cut a release, run
`scripts/prepare-release.sh X.Y.Z` on a `release/X.Y.Z` branch. It moves the Unreleased
entries into a dated `X.Y.Z` section and bumps the version in `otel.sh`. Merging the release
branch into `main` publishes a GitHub release using that section as its notes.

## [Unreleased]

### Added
- Batch mode (`OTEL_SHELL_BATCH_MODE=true`): log records are spooled to disk and exported by one
  background process, on a record count (`OTEL_BLRP_MAX_EXPORT_BATCH_SIZE`) or a time interval
  (`OTEL_BLRP_SCHEDULE_DELAY`). The process drains the queue if the main shell dies.
- Metrics batching: a separate export interval (`OTEL_METRIC_EXPORT_INTERVAL`, default 60 s) and
  chunked requests (`OTEL_SHELL_METRICS_MAX_BATCH`, default 500 series).
- `otel_gauge_set_many`: record many gauge points from TSV on stdin.
- `OTEL_SHELL_GAUGE_KEEP` to re-export gauges on every flush.
- `examples/otel-wrap.sh`: run any command and ship its stdout and stderr as OTLP logs, keeping
  the exit code and passing output through.
- Man page `otel.sh(3)`.
- Debian (bookworm, trixie) and RPM packages, and a GitHub Pages apt repository.
- GitHub Actions workflows for tests, releases and packaging.

### Changed
- Removed the python dependency. JSON escaping, base64, hashing and number handling now use
  shell builtins only, with no forks on the hot path. Output is identical to the previous
  implementation except for non-ASCII characters, which are passed through as UTF-8.
- Timestamps use `$EPOCHREALTIME` (bash 5+, zsh via `zsh/datetime`), then `printf '%(%s)T'`
  (bash 4.2+), then `$SECONDS` with a base synced from `date`, then `date +%s`. Whole-second
  clocks emulate sub-second precision.
- Gauges are exported only if updated since the last flush, unless `OTEL_SHELL_GAUGE_KEEP=true`.
- In batch mode, metrics export on their own interval instead of the logs interval.

### Fixed
- zsh: the exit flush no longer fires when `otel_init` returns (uses the `zshexit` hook).
- zsh: unmatched globs in the metrics flush no longer abort it.
