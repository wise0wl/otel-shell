# Changelog

All notable changes to otel.sh are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses
[Semantic Versioning](https://semver.org/).

Release process: add entries under `## [Unreleased]` as you work. To cut a release, run
`scripts/prepare-release.sh X.Y.Z` on a `release/X.Y.Z` branch. It moves the Unreleased
entries into a dated `X.Y.Z` section and bumps the version in `otel.sh`. Merging the release
branch into `main` publishes a GitHub release using that section as its notes.

## [0.2.0]

### Added
- Batch-mode metrics now go through a FIFO-backed aggregator instead of one state file per
  series: `otel_gauge_set`, `otel_counter_add` and `otel_histogram_record` write a single line to
  a named pipe (`mkfifo`), and a background `awk` process accumulates gauges (last-value-wins,
  evicted if untouched since the last flush), counters and histograms (both cumulative, never
  evicted) and serializes them to OTLP JSON on flush. Benchmarked at ~0.13s of writer-side cost
  for 5,850 gauge updates in one tick, versus ~6.3s against the old per-file mechanism. Only
  active when `OTEL_SHELL_BATCH_MODE=true`; falls back to the original per-file path if `mkfifo`
  fails or batch mode is off.
- `OTEL_SHELL_METRIC_LINE_MAX` (default 4000): caps the byte size of a fifo-aggregator line from
  `otel_gauge_set`/`otel_counter_add`/`otel_histogram_record`, kept under Linux's 4096-byte
  `PIPE_BUF` so concurrent writers' lines can't interleave; an oversized line is dropped with a
  warning instead of risking a corrupted stream.
- `otel_metrics_export_raw`: export a pre-built OTLP metrics JSON array, used by the fifo
  aggregator's flush path.

### Changed
- `otel_flush` and the background batch processor's metric-interval tick now also flush the fifo
  aggregator (`_otel_metrics_fifo_flush`) when it's active, in addition to the existing per-file
  `_otel_metrics_flush`.
- `_otel_shutdown` stops the metrics aggregator process only after the final flush has read its
  answer back, and the background daemon kills it if the parent shell dies without running its
  exit handler, so the aggregator is never left running or holding the fifo open.

### Fixed
- Tests: the metrics-flush test harness's stub `curl` counted exported series by their
  `"description":` field, which the new fifo aggregator's OTLP JSON omits when empty (valid per
  OTLP: `description` defaults to `""`, and a default-valued proto3 field may be omitted in JSON).
  That made the daemon metrics-export test fail under bash and zsh alike, since it exercises the
  new fifo path; the stub now counts the `"unit":` field, which both the per-file and aggregator
  serializers always emit exactly once per metric.

## [0.1.0]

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
