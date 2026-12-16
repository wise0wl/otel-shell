# otel.sh — OpenTelemetry for shell scripts

A single-file OpenTelemetry SDK for **bash 3.2+, bash 4.x and zsh 5+**. It sends
**logs, traces and metrics** to any OTLP/HTTP endpoint (an OpenTelemetry Collector,
Grafana Alloy, Tempo/Loki/Mimir gateways, a vendor's OTLP ingest, ...) using
OTLP/HTTP with a JSON payload.

Use it when the thing you need to observe is a shell script: a database migration, a
backup job, a deploy step, a cron job, a CI helper, a container entrypoint. These
rarely have an OpenTelemetry SDK, and their logs are often lost (for example, when pod
log scraping is disabled).

- One file to source, no build step, no daemon to install.
- Dependencies: `curl`, `awk`, `sed`, `mktemp`, and `openssl` or `/dev/urandom`.
- **No python, perl, xxd or base64 needed.** JSON escaping, base64 of trace/span IDs, metric
  IDs, type detection and timestamps are all done with shell builtins.
- Configured through the standard `OTEL_*` environment variables.

> Status: v0.1.0. Not an official OpenTelemetry SDK. OTLP/HTTP JSON only (no gRPC,
> no protobuf), because that is the only protocol practical in pure shell.

## Contents

- [Installation](#installation)
- [Quick start](#quick-start)
- [Running a command and capturing its output (`otel-wrap.sh`)](#running-a-command-and-capturing-its-output-otel-wrapsh)
- [Kubernetes init container example](#kubernetes-init-container-example)
- [API reference](#api-reference)
- [Configuration](#configuration)
- [Batch mode](#batch-mode)
- [Behavior and limitations](#behavior-and-limitations)
- [Testing](#testing)
- [Releases and packaging](#releases-and-packaging)
- [License](#license)
- [Repository layout](#repository-layout)

## Installation

Pick one. Every method installs the same files: the library at
`/usr/share/otel-shell/otel.sh`, the `otel-wrap` command, and the `otel.sh(3)` man page.

### Install from the apt repository

Each release is published as an apt repository on GitHub Pages, at
`https://wise0wl.github.io/otel-shell/` (replace `wise0wl/otel-shell` with this repository's path). It has two
suites, one per Debian release:

| Suite | Debian | Use it on |
|---|---|---|
| `trixie` | 13 (stable) | Debian 13, Ubuntu 24.04 and newer |
| `bookworm` | 12 (oldstable) | Debian 12, Ubuntu 22.04 |

The package is architecture-independent (shell scripts), so the same suites work on Ubuntu and
on any CPU architecture. Ubuntu has no suite of its own; pick the one with the closest `bash`
and `curl`, as in the table.

```bash
# 1. trust the repository key
sudo install -d -m 0755 /etc/apt/keyrings
sudo curl -fsSL https://wise0wl.github.io/otel-shell/otel-shell.gpg -o /etc/apt/keyrings/otel-shell.gpg

# 2. add the source (replace trixie with bookworm if needed)
echo "deb [signed-by=/etc/apt/keyrings/otel-shell.gpg] https://wise0wl.github.io/otel-shell trixie main" \
  | sudo tee /etc/apt/sources.list.d/otel-shell.list

# 3. install
sudo apt-get update
sudo apt-get install otel-shell
```

If the maintainers have not configured a signing key, the repository is unsigned. Then skip step 1
and use `deb [trusted=yes] https://wise0wl.github.io/otel-shell trixie main`. Only do that if you trust
the network path and the repository.

Upgrade with the normal `apt-get update && apt-get upgrade`.

*For maintainers:* the repository lives on the `gh-pages` branch. Enable it once under
**Settings > Pages > Source: Deploy from a branch > `gh-pages` / root**. To sign it, add the
repository secrets `APT_GPG_PRIVATE_KEY` (`gpg --armor --export-secret-keys KEYID`) and, if the
key has a passphrase, `APT_GPG_PASSPHRASE`.

### Install a package from a GitHub release

Every [release](../../releases) has these assets: `otel-shell_VERSION-1+deb12_all.deb` (Debian 12),
`otel-shell_VERSION-1+deb13_all.deb` (Debian 13) and `otel-shell-VERSION-1.noarch.rpm`, plus
`SHA256SUMS-packages`.

```bash
# Debian / Ubuntu
gh release download --otel-shell wise0wl/otel-shell --pattern '*+deb13_all.deb'      # or +deb12
sudo apt-get install ./otel-shell_*_all.deb

# RHEL, Rocky, AlmaLinux, Fedora, Amazon Linux
gh release download --otel-shell wise0wl/otel-shell --pattern '*.noarch.rpm'
sudo dnf install ./otel-shell-*.noarch.rpm
```

### From source

```bash
sudo sh packaging/install.sh / /usr/local      # DESTDIR PREFIX
# or just copy otel.sh anywhere and source it
```

After installing: `man otel.sh`, and in scripts `. /usr/share/otel-shell/otel.sh`.

## Quick start

```bash
. /path/to/otel.sh

export OTEL_SERVICE_NAME="nightly-backup"
export OTEL_EXPORTER_OTLP_ENDPOINT="http://otel-collector:4318"

otel_init                                   # reads OTEL_* env vars, installs the exit handler

otel_log_info  "backup started" "job.id=42" "target=/mnt/data"
otel_log_error "checksum mismatch" "file=a.tar.gz" "error.code=ECHECKSUM"
```

`otel_init` is called automatically on the first `otel_*` call if you forget it. Pending
telemetry is flushed when the script exits (including on SIGTERM and SIGINT). To try it
without a collector, set `OTEL_LOGS_EXPORTER=console` to print payloads to stderr.

Attributes are passed as `key=value` arguments. Values are typed automatically:
integers become `intValue`, floats `doubleValue`, `true`/`false` `boolValue`, anything
else `stringValue`.

## Running a command and capturing its output (`otel-wrap.sh`)

The most common use is **shipping the output of a script you don't want to modify**.
`examples/otel-wrap.sh` runs any command, forwards its output, and sends every line as a
log record:

```bash
OTEL_SERVICE_NAME=db-migration \
OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector:4318 \
  examples/otel-wrap.sh ./migrate.sh --env prod
```

| Behavior | Detail |
|---|---|
| stdout lines | sent as **INFO**, with attribute `log.iostream=stdout` |
| stderr lines | sent as **WARN** (override with `OTEL_WRAP_STDERR_SEVERITY`), `log.iostream=stderr` |
| Pass-through | every line is also written back to the original stdout/stderr, so `kubectl logs` and CI logs still work |
| Exit code | the wrapped command's exit code is returned unchanged |
| Start/finish | emits `command starting`, then `command finished` (INFO) or `command failed` (ERROR, with `process.exit.code`) |
| Batching | on by default (see [Batch mode](#batch-mode)) |

`OTEL_SH` can point at `otel.sh` if it is not in the directory above the wrapper.

## Kubernetes init container example

If pod log scraping is disabled, wrap the migration so its output goes straight to your
collector:

```yaml
initContainers:
  - name: migrate
    image: your-migration-image      # needs bash, curl, awk, sed, mktemp, openssl; plus otel.sh and otel-wrap.sh
    command: ["/opt/otel/examples/otel-wrap.sh", "/app/migrate.sh"]
    env:
      - name: OTEL_SERVICE_NAME
        value: my-service-migration
      - name: OTEL_EXPORTER_OTLP_ENDPOINT
        value: http://otel-collector.observability.svc:4318
      - name: OTEL_BLRP_SCHEDULE_DELAY      # export at least every 2s
        value: "2000"
      - name: POD_NAME
        valueFrom: { fieldRef: { fieldPath: metadata.name } }
      - name: POD_NS
        valueFrom: { fieldRef: { fieldPath: metadata.namespace } }
      - name: OTEL_RESOURCE_ATTRIBUTES      # must be listed after POD_NAME / POD_NS
        value: "k8s.pod.name=$(POD_NAME),k8s.namespace.name=$(POD_NS),k8s.container.name=migrate"
```

Things to check:

- **Image contents.** Minimal images (for example Alpine) may lack `bash` and `curl`, and
  busybox `awk`/`sed` can behave differently. Test in the real image.
- **Collector reachability.** An init container starts before sidecars. Point it at a
  cluster-level collector Service, not a sidecar on localhost.
- **Hard kills.** An OOM-kill or SIGKILL skips the exit flush. Lower
  `OTEL_BLRP_SCHEDULE_DELAY` so less is ever unsent.
- **Failures still fail the pod.** The wrapper preserves the exit code.

## API reference

### Initialization and shutdown

| Function | Purpose |
|---|---|
| `otel_init [service_name] [scope_name] [scope_version]` | Initialize from `OTEL_*` env vars. Arguments override the env. Idempotent. |
| `otel_flush` | Export pending logs and metrics now. Called automatically on exit. Open spans are **not** exported. |

### Logs

```bash
otel_log_info  "message" "key=value" ...
otel_log <SEVERITY> "message" "key=value" ...
```

Shortcuts: `otel_log_trace`, `otel_log_debug`, `otel_log_info`, `otel_log_warn`,
`otel_log_error`, `otel_log_fatal`. Severities map to the OTel SeverityNumber values
(including `DEBUG2`, `INFO3` and the like). If a span is active, the record carries its
trace and span IDs.

### Traces

```bash
otel_span_start "process-batch" "INTERNAL"      # kind: INTERNAL (default) SERVER CLIENT PRODUCER CONSUMER
my_span="$_OTEL_SPAN_ID"                        # save the ID right away

otel_span_set_attr  "$my_span" "batch.size" 500
otel_span_add_event "$my_span" "cache.miss" "key=user:7"
otel_span_set_status "$my_span" ERROR "disk full"      # optional
otel_span_end "$my_span" OK                             # OK | ERROR | UNSET, optional message
```

> **Important: call `otel_span_start` directly, never inside `$(...)`.** It reports the new
> span through the globals `_OTEL_SPAN_ID` and `_OTEL_TRACE_ID`. A command substitution
> runs in a subshell, so those assignments would be lost.

Spans nest automatically: a span started while another is active becomes its child, and
`otel_span_end` restores the parent as the active span. You can also pass a parent span ID
as the third argument to `otel_span_start`.

**Propagating context to child processes** (W3C `traceparent`):

```bash
otel_context_inject        # exports TRACEPARENT for the active span
./child-script.sh          # its otel_init picks up TRACEPARENT as the parent
```

`otel_init` reads an incoming `TRACEPARENT` automatically, or call `otel_context_extract`
yourself.

### Metrics

```bash
otel_counter_add     "jobs.processed" 1 "{job}" "queue=default"   # cumulative sum
otel_gauge_set       "queue.depth"    42 "{item}" "queue=default" # last value
otel_histogram_record "job.duration"  183 "ms" "queue=default"    # explicit-bucket histogram
```

Arguments are `name value [unit] [key=value ...]`. Each unique name plus attribute set is
tracked separately. Default histogram bounds are
`0 5 10 25 50 75 100 250 500 750 1000 2500 5000 7500 10000`.

**Many points at once: `otel_gauge_set_many`.** Reads stdin, one point per line, fields
separated by TABs: `name  value  unit  key=value  key=value ...` (blank lines and `#` comments
are skipped, malformed lines are warned about and skipped):

```bash
# one sample of one connection: several fields, same attributes
peer="peer=10.0.0.5:443"
printf '%s\t%s\t%s\t%s\n' \
    tcp.rtt     12   ms "$peer" \
    tcp.cwnd    10   1  "$peer" \
    tcp.retrans  0   1  "$peer" \
  | otel_gauge_set_many
```

All points in one call share one timestamp. Consecutive points with identical attributes reuse
the attribute JSON and its hash. (A loop of plain `otel_gauge_set` calls gets the same reuse, so
speed is about the same; `otel_gauge_set_many` is mainly more convenient.)

**When metrics are exported**

- At `otel_flush` and at exit, always.
- In [batch mode](#batch-mode), also every `OTEL_METRIC_EXPORT_INTERVAL` (default 60 s) by the
  background process. **Long-running scripts should enable batch mode**, otherwise metrics are
  only exported when the script ends.
- Counters and histograms are cumulative and are exported on every flush.
- **Gauges are exported only if they were updated since the last flush**, then forgotten.
  This keeps short-lived series (for example one per connection) from being re-reported forever.
  Set `OTEL_SHELL_GAUGE_KEEP=true` to re-export every gauge on every flush instead.
- Large sets are sent in requests of at most `OTEL_SHELL_METRICS_MAX_BATCH` series (default 500).
- Gauge values must be numbers; a series with a non-numeric value is skipped.

## Configuration

Standard OpenTelemetry environment variables are supported:

| Variable | Default | Notes |
|---|---|---|
| `OTEL_SDK_DISABLED` | `false` | `true` turns every call into a no-op |
| `OTEL_SERVICE_NAME` | `unknown_service` | `service.name` resource attribute |
| `OTEL_RESOURCE_ATTRIBUTES` | | `k=v,k=v` extra resource attributes |
| `OTEL_LOGS_EXPORTER` / `OTEL_TRACES_EXPORTER` / `OTEL_METRICS_EXPORTER` | `otlp` | `otlp`, `console` (prints to stderr), `none` |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://localhost:4318` | `/v1/logs`, `/v1/traces`, `/v1/metrics` is appended |
| `OTEL_EXPORTER_OTLP_{LOGS,TRACES,METRICS}_ENDPOINT` | | Per-signal URL, used as given |
| `OTEL_EXPORTER_OTLP_HEADERS` (and per-signal) | | `key=value,key2=value2`, for auth |
| `OTEL_EXPORTER_OTLP_TIMEOUT` | `10000` | ms, rounded up to whole seconds for curl |
| `OTEL_EXPORTER_OTLP_COMPRESSION` | `none` | `gzip` |
| `OTEL_EXPORTER_OTLP_CERTIFICATE` / `_CLIENT_CERTIFICATE` / `_CLIENT_KEY` | | TLS / mTLS file paths |
| `OTEL_ATTRIBUTE_COUNT_LIMIT` | `128` | |
| `OTEL_LOG_LEVEL` | `info` | SDK's own diagnostics: `debug`, `info`, `warn`, `error` |
| `TRACEPARENT` | | parent context from the calling process |

Shell-specific variables:

| Variable | Default | Notes |
|---|---|---|
| `OTEL_SHELL_BATCH_MODE` | `false` | `true` enables [batch mode](#batch-mode) |
| `OTEL_METRIC_EXPORT_INTERVAL` | `60000` | batch mode: ms between metric exports (whole seconds) |
| `OTEL_SHELL_METRICS_MAX_BATCH` | `500` | max metric series per export request |
| `OTEL_SHELL_GAUGE_KEEP` | `false` | `true`: re-export gauges every flush even if not updated |
| `OTEL_BLRP_SCHEDULE_DELAY` | `5000` | batch mode: max ms between **log** exports (whole seconds) |
| `OTEL_BLRP_MAX_EXPORT_BATCH_SIZE` | `512` | batch mode: export as soon as this many records are queued |
| `OTEL_BLRP_MAX_QUEUE_SIZE` | `2048` | batch mode: records beyond this are dropped |

Failed exports are retried up to 3 times with exponential backoff (1s, 2s).

## Batch mode

By default each `otel_log` call performs one HTTP request. That is simple and loses
nothing on a crash, but is slow for chatty scripts, and an unreachable collector stalls
every line.

With `OTEL_SHELL_BATCH_MODE=true`:

1. `otel_log` writes each record to its own file in a private spool directory (temp file
   plus `mv`, so it is atomic and safe from pipeline subshells).
2. A single background process owns exporting. Every second it checks the queue and exports:
   - **full batches** as soon as `OTEL_BLRP_MAX_EXPORT_BATCH_SIZE` records are queued, and
   - **everything queued** once `OTEL_BLRP_SCHEDULE_DELAY` has elapsed, and
   - **metrics** every `OTEL_METRIC_EXPORT_INTERVAL` (a separate, slower clock).
3. On exit, the remaining records are flushed. If the main process dies without running its
   exit handler, the background process drains the queue and then stops itself.

Records are deleted only after a successful or finally-failed export, and a lock prevents the
background process and the exit flush from sending the same records twice.

## Behavior and limitations

- **Cost per call.** The hot path (attributes, escaping, timestamps, metric state) uses
  builtins only. Measured per `otel_gauge_set` with three attributes: about 0.3 ms when the
  attributes repeat the previous call's (the usual case for a loop sampling one connection), and
  about 4 ms (bash 3.2), 2.7 ms (bash 5) or 1.5 ms (zsh) when every call has new attributes.
  Exporting 500 series takes roughly 0.3-0.4 s. Trace/span ID generation still calls `openssl`
  or `od`, and counters with float values call `awk`.
- **Timestamps** use the cheapest clock the shell has:

  | Shell | Clock | Precision |
  |---|---|---|
  | zsh | `zmodload zsh/datetime` (`$EPOCHREALTIME`) | microseconds, no fork |
  | bash 5.0+ | `$EPOCHREALTIME` | microseconds, no fork |
  | bash 4.2+ without `EPOCHREALTIME` | `printf '%(%s)T'` builtin | whole seconds, no fork |
  | bash 3.2 - 4.1 (macOS `/bin/bash`) | `$SECONDS` + a base synced from `date` every 10 s | whole seconds, about one fork per 10 s |
  | anything else | `date +%s` | whole seconds, one fork per call |

  The `$SECONDS` clock is exact (bash derives it from whole epoch seconds, and follows wall-clock
  changes). The one way to break it is a script that **assigns** `SECONDS`, which is common for
  timing code: setting it to `0` is detected and re-synced immediately, but setting it to a larger
  value skews timestamps by that amount until the next re-sync (at most 10 s).

  For the whole-second clocks, nanoseconds are *emulated*: `seconds * 1000000000` plus a
  1 microsecond step per record within the same second, so records from one process keep
  their order but sub-second values are not real wall-clock time.
- **Non-ASCII text** is passed through as UTF-8 (not `\uXXXX`-escaped); control characters
  are escaped.
- **At-most-once delivery, no persistence.** If an export fails after its retries, those
  records are dropped. A SIGKILL can lose records that were still queued.
- **zsh:** the exit flush uses the `zshexit` hook, which runs when the main shell exits but
  not for `( subshells )`. In batch mode the background process covers that case within about
  a second.
- Sourcing the file twice is safe (load guard). It installs EXIT/SIGTERM/SIGINT handlers and
  composes with an existing bash `EXIT` trap.
- Unclosed spans are reported as a warning at exit and are not exported.

## Testing

```bash
bash tests/run_tests.sh        # bash
zsh  tests/run_tests.sh        # zsh
bash tests/run_tests.sh -v     # show passing tests too
```

The tests need no network. Exporters are set to `none`, and the batch-processor tests put a
stub `curl` on `PATH` that counts the records in each POST.

## Releases and packaging

Branches and workflows (`.github/workflows/`):

| Workflow | Runs when | Does |
|---|---|---|
| `test.yml` | push to `release/**`; pull requests into `release/**` or `main` | lint, then the test suite on Ubuntu (bash 5.1, 5.2, zsh) and macOS (bash 3.2, brew bash 5, zsh) |
| `release.yml` | a `release/*` pull request is **merged into `main`** | tests the merge commit, tags `vX.Y.Z`, creates the GitHub release with the changelog section as notes and the source tarball, `otel.sh`, `otel-wrap.sh`, man page and `SHA256SUMS` attached |
| `packages.yml` | after `release.yml`; or run by hand with a tag | builds `.deb` for Debian 12 and 13 and a noarch `.rpm`, smoke-tests installing them, attaches them to the release, and updates the apt repository on `gh-pages` |

To cut a release:

```bash
git switch -c release/1.2.3 main
scripts/prepare-release.sh 1.2.3      # CHANGELOG [Unreleased] -> [1.2.3], bumps otel.sh and this README
git commit -am "Release 1.2.3" && git push -u origin release/1.2.3
# open a pull request into main; tests run; merge it
```

Day-to-day changes go under `## [Unreleased]` in [CHANGELOG.md](CHANGELOG.md). The release
workflow fails if the version in `otel.sh` has no changelog entries, if the tag already exists, or
if the branch name (`release/X.Y.Z`) disagrees with the version.

## License

Apache License 2.0. See [LICENSE](LICENSE).

## Repository layout

| Path | Contents |
|---|---|
| `otel.sh` | the library |
| `man/otel.sh.3` | man page (usage, configuration, examples) |
| `CHANGELOG.md` | release notes; the release workflow publishes the matching section |
| `scripts/` | `prepare-release.sh`, `release-notes.sh` |
| `packaging/` | `install.sh`, `build-deb.sh`, `build-rpm.sh`, `rpm/otel-shell.spec`, `apt/update-otel-shell.sh` |
| `.github/workflows/` | `test.yml`, `release.yml`, `packages.yml` |
| `examples/basic-logs.sh`, `basic-traces.sh`, `basic-metrics.sh` | one runnable example per signal |
| `examples/otel-wrap.sh` | run a command and ship its output as logs |
| `examples/distributed-tracing-curl.sh` | propagate a span's `traceparent` to `curl`, by hand and via an alias |
| `tests/run_tests.sh` | unit and integration tests |
| `opentelemetry-specification/` | reference copy of the OTel specification |
