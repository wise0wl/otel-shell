#!/usr/bin/env bash
# =============================================================================
# basic-metrics.sh — OTel Shell SDK: Metrics example
#
# Demonstrates Counter, Gauge, and Histogram metric instruments.
# Metrics are accumulated in memory and exported on otel_flush / script exit.
#
# Usage:
#   OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 \
#   OTEL_SERVICE_NAME=my-metrics-demo \
#   bash examples/basic-metrics.sh
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "${SCRIPT_DIR}/../otel.sh"

export OTEL_SERVICE_NAME="${OTEL_SERVICE_NAME:-shell-metrics-example}"
export OTEL_EXPORTER_OTLP_ENDPOINT="${OTEL_EXPORTER_OTLP_ENDPOINT:-http://localhost:4318}"

otel_init

# ---------------------------------------------------------------------------
# Counter — monotonically increasing value; tracks how many times something
# happened. Values are cumulative from the start of the process.
#
# Usage: otel_counter_add <metric_name> <increment> [unit] [key=value ...]
# ---------------------------------------------------------------------------

# Simulate HTTP request tracking
otel_counter_add "http.server.request.count" 15 "{requests}" \
    "http.method=GET" "http.route=/api/v1/users" "http.status_code=200"
otel_counter_add "http.server.request.count" 3 "{requests}" \
    "http.method=POST" "http.route=/api/v1/users" "http.status_code=201"
otel_counter_add "http.server.request.count" 2 "{requests}" \
    "http.method=GET" "http.route=/api/v1/users" "http.status_code=404"

# Simulate byte counters
otel_counter_add "http.server.response.size" 204800 "By" \
    "http.method=GET" "http.route=/api/v1/users"

# Simulate error counting
otel_counter_add "errors.total" 2 "{errors}" "error.type=validation"
otel_counter_add "errors.total" 1 "{errors}" "error.type=timeout"

# ---------------------------------------------------------------------------
# Gauge — records the current (point-in-time) value of something.
# The value can go up or down.
#
# Usage: otel_gauge_set <metric_name> <value> [unit] [key=value ...]
# ---------------------------------------------------------------------------

# System memory (bytes)
otel_gauge_set "system.memory.usage" 1073741824 "By" "state=used"
otel_gauge_set "system.memory.usage" 536870912  "By" "state=free"
otel_gauge_set "system.memory.usage" 134217728  "By" "state=cached"

# Current connection pool depth
otel_gauge_set "db.pool.connections" 8 "{connections}" "pool=primary" "state=active"
otel_gauge_set "db.pool.connections" 4 "{connections}" "pool=primary" "state=idle"

# CPU utilization percentage (gauge, not counter)
otel_gauge_set "system.cpu.utilization" 0.42 "1" "cpu=0" "state=user"
otel_gauge_set "system.cpu.utilization" 0.05 "1" "cpu=0" "state=system"

# ---------------------------------------------------------------------------
# Histogram — records the statistical distribution of values. Useful for
# latency, request sizes, queue depths at time of processing, etc.
#
# Usage: otel_histogram_record <metric_name> <value> [unit] [key=value ...]
# Values are bucketed against the default OTel explicit bounds.
# ---------------------------------------------------------------------------

# Simulate HTTP request duration recordings (in seconds)
request_durations="0.045 0.120 0.230 0.089 0.340 0.012 0.560 0.078 0.195 0.420"
for dur in $request_durations; do
    otel_histogram_record "http.server.request.duration" "$dur" "s" \
        "http.method=GET" "http.route=/api/v1/users"
done

# Simulated DB query durations (milliseconds)
otel_histogram_record "db.client.query.duration" 5.2   "ms" "db.operation=SELECT" "db.name=users"
otel_histogram_record "db.client.query.duration" 12.8  "ms" "db.operation=SELECT" "db.name=users"
otel_histogram_record "db.client.query.duration" 3.1   "ms" "db.operation=INSERT" "db.name=users"
otel_histogram_record "db.client.query.duration" 145.0 "ms" "db.operation=SELECT" "db.name=users"

# ---------------------------------------------------------------------------
# Flush — export all accumulated metrics to the OTLP endpoint.
# This is also called automatically on script exit.
# ---------------------------------------------------------------------------

echo "Exporting metrics to ${OTEL_EXPORTER_OTLP_ENDPOINT}/v1/metrics ..."
otel_flush
echo "Done."
