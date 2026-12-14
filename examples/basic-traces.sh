#!/usr/bin/env bash
# =============================================================================
# basic-traces.sh — OTel Shell SDK: Traces example
#
# Demonstrates span creation, nesting, attributes, events, and W3C trace
# context propagation to child processes.
#
# Usage:
#   OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 \
#   OTEL_SERVICE_NAME=my-trace-demo \
#   bash examples/basic-traces.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "${SCRIPT_DIR}/../otel.sh"

export OTEL_SERVICE_NAME="${OTEL_SERVICE_NAME:-shell-traces-example}"
export OTEL_EXPORTER_OTLP_ENDPOINT="${OTEL_EXPORTER_OTLP_ENDPOINT:-http://localhost:4318}"

otel_init

# ---------------------------------------------------------------------------
# Extract parent context from TRACEPARENT env var (if set by a parent process)
# This enables distributed tracing across processes.
# ---------------------------------------------------------------------------
otel_context_extract || true   # no-op if TRACEPARENT is not set

# ---------------------------------------------------------------------------
# Root span: represents the entire job lifecycle
#
# IMPORTANT: Call otel_span_start WITHOUT $() capture so global variables
# _OTEL_SPAN_ID and _OTEL_TRACE_ID are set in the current shell. Save the
# span ID to a local variable immediately after the call.
#
# Usage:
#   otel_span_start <name> [kind] [parent_span_id]
#   my_span="$_OTEL_SPAN_ID"   # must read BEFORE starting a child span
# kind: INTERNAL (default), SERVER, CLIENT, PRODUCER, CONSUMER
# ---------------------------------------------------------------------------

otel_span_start "process-backup-job" "INTERNAL"
job_span="$_OTEL_SPAN_ID"    # save before child spans overwrite _OTEL_SPAN_ID

otel_span_set_attr "$job_span" "job.id"    "backup-$(date +%s)"
otel_span_set_attr "$job_span" "job.type"  "incremental"
otel_span_set_attr "$job_span" "job.owner" "cron"

# ---------------------------------------------------------------------------
# Child span 1: reading source files (explicit parent)
# ---------------------------------------------------------------------------

otel_span_start "read-source-files" "INTERNAL" "$job_span"
read_span="$_OTEL_SPAN_ID"
otel_span_set_attr "$read_span" "file.path"      "/mnt/data"
otel_span_set_attr "$read_span" "file.recursive" "true"

# Add events to mark significant moments within the span
otel_span_add_event "$read_span" "directory.opened" "path=/mnt/data"
sleep 0.05   # simulate work

FILE_COUNT=150
otel_span_add_event "$read_span" "files.enumerated" \
    "count=${FILE_COUNT}" \
    "size_bytes=524288000"

otel_span_end "$read_span" "OK"

# ---------------------------------------------------------------------------
# Child span 2: compress data (CLIENT kind to an external tool)
# ---------------------------------------------------------------------------

otel_span_start "compress-data" "INTERNAL" "$job_span"
compress_span="$_OTEL_SPAN_ID"
otel_span_set_attr "$compress_span" "compression.algorithm" "gzip"
otel_span_set_attr "$compress_span" "compression.level"     "6"
sleep 0.08   # simulate compression

otel_span_add_event "$compress_span" "compression.complete" \
    "input_bytes=524288000" \
    "output_bytes=201326592" \
    "ratio=0.384"

otel_span_end "$compress_span" "OK"

# ---------------------------------------------------------------------------
# Child span 3: upload to remote storage (CLIENT kind — talking to external)
# ---------------------------------------------------------------------------

otel_span_start "upload-to-storage" "CLIENT" "$job_span"
upload_span="$_OTEL_SPAN_ID"
otel_span_set_attr "$upload_span" "net.peer.name"    "storage.example.com"
otel_span_set_attr "$upload_span" "net.peer.port"    "443"
otel_span_set_attr "$upload_span" "rpc.system"       "http"
otel_span_set_attr "$upload_span" "http.method"      "PUT"
otel_span_set_attr "$upload_span" "http.url"         "https://storage.example.com/backup/data.tar.gz"

sleep 0.12  # simulate network transfer

# Simulate a retried upload
otel_span_add_event "$upload_span" "upload.attempt" "attempt=1"
sleep 0.05
otel_span_add_event "$upload_span" "upload.attempt" "attempt=2" "retry_reason=timeout"
sleep 0.05

otel_span_set_attr "$upload_span" "http.status_code" "200"
otel_span_end "$upload_span" "OK"

# ---------------------------------------------------------------------------
# Propagate trace context to a child process (if spawning subprocesses)
# After otel_context_inject, TRACEPARENT is exported so child scripts see it.
# ---------------------------------------------------------------------------

otel_context_inject

# Uncomment to demonstrate propagation to a child process:
# TRACEPARENT="$TRACEPARENT" bash -c '. ./otel.sh; otel_init; otel_log_info "I am a child process"'

# ---------------------------------------------------------------------------
# End the root span — this exports it to the collector
# ---------------------------------------------------------------------------

otel_span_end "$job_span" "OK"

# ---------------------------------------------------------------------------
# Error span example: demonstrate error status and message
# ---------------------------------------------------------------------------

otel_span_start "failing-operation" "INTERNAL"
error_span="$_OTEL_SPAN_ID"
otel_span_set_attr "$error_span" "db.system"    "postgresql"
otel_span_set_attr "$error_span" "db.statement" "SELECT * FROM large_table"
otel_span_add_event "$error_span" "exception" \
    "exception.type=ConnectionTimeout" \
    "exception.message=connection to 10.0.0.5:5432 timed out" \
    "exception.escaped=true"
otel_span_end "$error_span" "ERROR" "database connection timed out"

# otel_flush is called automatically on EXIT; explicit call here for clarity
otel_flush

echo "Trace sent to ${OTEL_EXPORTER_OTLP_ENDPOINT}/v1/traces"
echo "Active trace ID: ${_OTEL_TRACE_ID:-none}"
echo "TRACEPARENT: ${TRACEPARENT:-not set}"
