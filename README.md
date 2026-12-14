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
- Optional: `python3`/`perl` (nanosecond timestamps on macOS), `xxd` or `python3`
  (spec-compliant base64 trace/span IDs).
- Configured through the standard `OTEL_*` environment variables.

> Status: v0.1.0. Not an official OpenTelemetry SDK. OTLP/HTTP JSON only (no gRPC,
> no protobuf), because that is the only protocol practical in pure shell.

## Contents

- [Quick start](#quick-start)
- [Running a command and capturing its output (`otel-wrap.sh`)](#running-a-command-and-capturing-its-output-otel-wrapsh)
- [Kubernetes init container example](#kubernetes-init-container-example)
- [API reference](#api-reference)
- [Configuration](#configuration)
- [Batch mode](#batch-mode)
- [Behavior and limitations](#behavior-and-limitations)
- [Testing](#testing)
- [Repository layout](#repository-layout)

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
tracked separately. Metrics are exported on `otel_flush` and at exit (and on the batch
interval in batch mode). Default histogram bounds are
`0 5 10 25 50 75 100 250 500 750 1000 2500 5000 7500 10000`.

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
| `OTEL_BLRP_SCHEDULE_DELAY` | `5000` | batch mode: max ms between exports (whole seconds) |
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
   - **everything queued** once `OTEL_BLRP_SCHEDULE_DELAY` has elapsed (this also flushes metrics).
3. On exit, the remaining records are flushed. If the main process dies without running its
   exit handler, the background process drains the queue and then stops itself.

Records are deleted only after a successful or finally-failed export, and a lock prevents the
background process and the exit flush from sending the same records twice.

## Behavior and limitations

- **Pure shell, so each log call forks several processes** (timestamp, JSON escaping, ID
  generation). It is fine for hundreds to low thousands of records per run, not for
  hot loops.
- **Timestamps** need GNU `date`, `python3` or `perl` for nanoseconds. Otherwise they have
  one-second precision.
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

## Repository layout

| Path | Contents |
|---|---|
| `otel.sh` | the library |
| `examples/basic-logs.sh`, `basic-traces.sh`, `basic-metrics.sh` | one runnable example per signal |
| `examples/otel-wrap.sh` | run a command and ship its output as logs |
| `tests/run_tests.sh` | unit and integration tests |
| `opentelemetry-specification/` | reference copy of the OTel specification |
