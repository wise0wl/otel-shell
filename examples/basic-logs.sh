#!/usr/bin/env bash
# =============================================================================
# basic-logs.sh — OTel Shell SDK: Logs example
#
# Demonstrates sending structured log records to an OTLP/HTTP endpoint.
# Run against a local OpenTelemetry Collector or Jaeger with OTLP support.
#
# Usage:
#   OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 \
#   OTEL_SERVICE_NAME=my-backup-job \
#   bash examples/basic-logs.sh
# =============================================================================

# Source the OTel library from the repo root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "${SCRIPT_DIR}/../otel.sh"

# ---------------------------------------------------------------------------
# Configuration — these can also be set as environment variables before running
# ---------------------------------------------------------------------------
export OTEL_SERVICE_NAME="${OTEL_SERVICE_NAME:-shell-logs-example}"
export OTEL_EXPORTER_OTLP_ENDPOINT="${OTEL_EXPORTER_OTLP_ENDPOINT:-http://localhost:4318}"
# export OTEL_LOGS_EXPORTER=console   # Uncomment to print to stderr instead

# Initialize the SDK (reads OTEL_* env vars)
otel_init

# ---------------------------------------------------------------------------
# Emit log records at various severity levels
# Each otel_log_* call accepts: message, then zero or more key=value attributes
# ---------------------------------------------------------------------------

otel_log_info "Backup job started" \
    "job.id=backup-$(date +%s)" \
    "job.type=incremental" \
    "target=/mnt/data"

otel_log_debug "Scanning source directory" \
    "path=/mnt/data" \
    "recursive=true"

# Simulate processing
FILE_COUNT=0
for i in 1 2 3 4 5; do
    FILE_COUNT=$((FILE_COUNT + 1))
    otel_log_debug "Processing file" \
        "file.index=${i}" \
        "file.name=data_${i}.tar.gz"
done

otel_log_info "Files enumerated" \
    "file.count=${FILE_COUNT}" \
    "scan.duration_ms=42"

# Simulate a warning condition
DISK_FREE_PCT=8
if [ "$DISK_FREE_PCT" -lt 10 ]; then
    otel_log_warn "Low disk space on destination" \
        "disk.free_pct=${DISK_FREE_PCT}" \
        "disk.path=/mnt/backup" \
        "threshold_pct=10"
fi

# Simulate a successful upload
otel_log_info "Backup transfer complete" \
    "bytes.transferred=524288000" \
    "duration_ms=1847" \
    "checksum=sha256:abc123"

# Simulate an error condition (controlled)
SIMULATE_ERROR="${SIMULATE_ERROR:-false}"
if [ "$SIMULATE_ERROR" = "true" ]; then
    otel_log_error "Checksum verification failed" \
        "file=/mnt/backup/data_3.tar.gz" \
        "expected=sha256:abc123" \
        "actual=sha256:badbeef" \
        "error.code=ECHECKSUM"
fi

otel_log_info "Backup job finished" \
    "status=success" \
    "files.processed=${FILE_COUNT}" \
    "exit.code=0"

# otel_flush is called automatically on EXIT via trap, but you can call it
# explicitly before long-running code that might not reach the end of the script.
otel_flush

echo "Done. Log records sent to ${OTEL_EXPORTER_OTLP_ENDPOINT}/v1/logs"
