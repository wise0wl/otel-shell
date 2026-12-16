#!/usr/bin/env bash
# =============================================================================
# run_tests.sh — Unit and integration tests for otel.sh
#
# Tests internal helper functions and the public API without requiring a real
# OTLP endpoint (uses OTEL_*_EXPORTER=none to suppress network calls).
#
# Usage:
#   bash tests/run_tests.sh           # run all tests
#   bash tests/run_tests.sh -v        # verbose (show pass details)
#   OTEL_DEBUG=1 bash tests/run_tests.sh  # include debug output
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

# ---------------------------------------------------------------------------
# Minimal test framework
# ---------------------------------------------------------------------------
_T_PASS=0
_T_FAIL=0
_T_SKIP=0
_T_VERBOSE="${1:-}"

_pass() {
    _T_PASS=$((_T_PASS + 1))
    [ "$_T_VERBOSE" = "-v" ] && printf '  \033[32mPASS\033[0m %s\n' "$1"
    return 0
}

_fail() {
    _T_FAIL=$((_T_FAIL + 1))
    printf '  \033[31mFAIL\033[0m %s\n' "$1"
    [ -n "${2:-}" ] && printf '         expected: %s\n' "$2"
    [ -n "${3:-}" ] && printf '         actual:   %s\n' "$3"
    return 0
}

_skip() {
    _T_SKIP=$((_T_SKIP + 1))
    printf '  \033[33mSKIP\033[0m %s (%s)\n' "$1" "${2:-}"
    return 0
}

assert_eq() {
    local name="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        _pass "$name"
    else
        _fail "$name" "$expected" "$actual"
    fi
}

assert_neq() {
    local name="$1" unexpected="$2" actual="$3"
    if [ "$unexpected" != "$actual" ]; then
        _pass "$name"
    else
        _fail "$name" "NOT: $unexpected" "$actual"
    fi
}

assert_contains() {
    local name="$1" needle="$2" haystack="$3"
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        _pass "$name"
    else
        _fail "$name" "contains: $needle" "$haystack"
    fi
}

assert_not_contains() {
    local name="$1" needle="$2" haystack="$3"
    if ! printf '%s' "$haystack" | grep -qF "$needle"; then
        _pass "$name"
    else
        _fail "$name" "should not contain: $needle" "$haystack"
    fi
}

assert_matches() {
    local name="$1" pattern="$2" value="$3"
    if printf '%s' "$value" | grep -qE "$pattern"; then
        _pass "$name"
    else
        _fail "$name" "matches: $pattern" "$value"
    fi
}

assert_empty() {
    local name="$1" value="$2"
    if [ -z "$value" ]; then
        _pass "$name"
    else
        _fail "$name" "(empty)" "$value"
    fi
}

assert_nonempty() {
    local name="$1" value="$2"
    if [ -n "$value" ]; then
        _pass "$name"
    else
        _fail "$name" "(non-empty)" "(empty string)"
    fi
}

assert_json_field() {
    # Check that a JSON string contains a key-value pair (simple grep-based check)
    local name="$1" json="$2" field="$3" expected_val="$4"
    if printf '%s' "$json" | grep -qF "\"${field}\":${expected_val}" || \
       printf '%s' "$json" | grep -qF "\"${field}\":\"${expected_val}\""; then
        _pass "$name"
    else
        _fail "$name" "\"${field}\":${expected_val}" "$json"
    fi
}

section() { printf '\n\033[1m=== %s ===\033[0m\n' "$1"; }

# ---------------------------------------------------------------------------
# Load library with all exporters disabled (no network calls)
# ---------------------------------------------------------------------------
export OTEL_SDK_DISABLED=false
export OTEL_SERVICE_NAME="test-service"
export OTEL_LOGS_EXPORTER=none
export OTEL_TRACES_EXPORTER=none
export OTEL_METRICS_EXPORTER=none
export OTEL_LOG_LEVEL=warn    # suppress internal debug noise

# Unset TRACEPARENT to avoid inheriting parent context in tests
unset TRACEPARENT TRACESTATE

# shellcheck source=../otel.sh
. "${REPO_DIR}/otel.sh"

otel_init "test-service" "test-scope" "0.1.0-test"

# =============================================================================
# SECTION: Utility functions
# =============================================================================
section "Utility Functions"

# _otel_is_true
_otel_is_true "true"  && _pass "_otel_is_true: 'true' is true"  || _fail "_otel_is_true: 'true' is true"
_otel_is_true "TRUE"  && _pass "_otel_is_true: 'TRUE' is true"  || _fail "_otel_is_true: 'TRUE' is true"
_otel_is_true "True"  && _pass "_otel_is_true: 'True' is true"  || _fail "_otel_is_true: 'True' is true"
! _otel_is_true "false" && _pass "_otel_is_true: 'false' is not true" || _fail "_otel_is_true: 'false' is not true"
! _otel_is_true ""      && _pass "_otel_is_true: '' is not true"       || _fail "_otel_is_true: '' is not true"
! _otel_is_true "1"     && _pass "_otel_is_true: '1' is not true"      || _fail "_otel_is_true: '1' is not true"
! _otel_is_true "yes"   && _pass "_otel_is_true: 'yes' is not true"    || _fail "_otel_is_true: 'yes' is not true"

# _otel_lowercase
assert_eq "_otel_lowercase: HELLO" "hello" "$(_otel_lowercase "HELLO")"
assert_eq "_otel_lowercase: mixed" "otlp"  "$(_otel_lowercase "OTLP")"

# =============================================================================
# SECTION: JSON Escaping
# =============================================================================
section "JSON Escaping"

assert_eq "escape: plain string"      "hello world"  "$(_otel_json_escape "hello world")"
assert_eq "escape: double quote"      'say \"hello\"' "$(_otel_json_escape 'say "hello"')"
assert_eq "escape: backslash"         'a\\b'         "$(_otel_json_escape 'a\b')"
assert_eq "escape: empty string"      ""             "$(_otel_json_escape "")"

result=$(_otel_json_escape "$(printf 'line1\nline2')")
assert_contains "escape: newline becomes \\n" '\n' "$result"
# Verify no actual newline in escaped output (count should be 0)
newline_count=$(printf '%s' "$result" | wc -l | tr -d ' \t')
assert_eq "escape: no literal newline in output" "0" "$newline_count"

result=$(_otel_json_escape "$(printf 'col1\tcol2')")
assert_contains "escape: tab becomes \\t" '\t' "$result"

# =============================================================================
# SECTION: Type Detection / AnyValue
# =============================================================================
section "AnyValue Type Detection"

assert_contains "_otel_value_type_json: string"   '"stringValue"'  "$(_otel_value_type_json "hello")"
assert_contains "_otel_value_type_json: int"      '"intValue"'     "$(_otel_value_type_json "42")"
assert_contains "_otel_value_type_json: neg int"  '"intValue"'     "$(_otel_value_type_json "-7")"
assert_contains "_otel_value_type_json: float"    '"doubleValue"'  "$(_otel_value_type_json "3.14")"
result=$(_otel_value_type_json "-1.5")
assert_contains "_otel_value_type_json: neg float" '"doubleValue"' "$result"
assert_contains "_otel_value_type_json: bool true" '"boolValue":true'  "$(_otel_value_type_json "true")"
assert_contains "_otel_value_type_json: bool false" '"boolValue":false' "$(_otel_value_type_json "false")"
assert_contains "_otel_value_type_json: empty string" '"stringValue":""' "$(_otel_value_type_json "")"
assert_contains "_otel_value_type_json: float w/ sci"  '"doubleValue"' "$(_otel_value_type_json "1.5e3")"

# Integers must be quoted in OTLP JSON (to preserve 64-bit precision)
result=$(_otel_value_type_json "12345")
assert_contains "intValue is quoted" '"12345"' "$result"

# Check that floats have actual numeric values (no quotes for JSON number)
result=$(_otel_value_type_json "3.14")
assert_not_contains "doubleValue is not quoted" '"3.14"' "$result"
assert_contains "doubleValue has raw number" ':3.14' "$result"

# =============================================================================
# SECTION: Attribute Building
# =============================================================================
section "Attribute Building"

result=$(_otel_attr_json "http.method" "GET")
assert_contains "attr: key name"   '"key":"http.method"'    "$result"
assert_contains "attr: string val" '"stringValue":"GET"'    "$result"

result=$(_otel_attr_json "count" "42")
assert_contains "attr: int val"    '"intValue":"42"'        "$result"

result=$(_otel_kv_args_to_attrs_json "method=GET" "status=200" "error=false")
assert_contains "kv_args: key method"  '"key":"method"'     "$result"
assert_contains "kv_args: string GET"  '"stringValue":"GET"' "$result"
assert_contains "kv_args: int 200"     '"intValue":"200"'   "$result"
assert_contains "kv_args: bool false"  '"boolValue":false'  "$result"

# Empty args should produce empty array
assert_eq "kv_args: empty" "[]" "$(_otel_kv_args_to_attrs_json)"

# =============================================================================
# SECTION: Trace/Span ID Generation
# =============================================================================
section "ID Generation"

trace_id=$(_otel_gen_trace_id)
assert_matches "trace_id: 32 hex chars"         '^[0-9a-f]{32}$' "$trace_id"
assert_nonempty "trace_id: not empty"           "$trace_id"
assert_neq      "trace_id: not all zeros" \
    "00000000000000000000000000000000" "$trace_id"

span_id=$(_otel_gen_span_id)
assert_matches "span_id: 16 hex chars"          '^[0-9a-f]{16}$' "$span_id"
assert_nonempty "span_id: not empty"            "$span_id"
assert_neq "span_id: not all zeros" "0000000000000000" "$span_id"

# Two generated IDs should differ (probabilistically)
trace_id2=$(_otel_gen_trace_id)
assert_neq "trace_id: two IDs differ" "$trace_id" "$trace_id2"

# =============================================================================
# SECTION: Timestamps
# =============================================================================
section "Timestamps"

ts=$(_otel_timestamp_ns)
assert_matches "timestamp: numeric"      '^[0-9]+$' "$ts"
assert_nonempty "timestamp: not empty"  "$ts"

# Should be a reasonable Unix timestamp in nanoseconds
# Since 2020-01-01: 1577836800000000000
ts_2020=1577836800000000000
awk_result=$(awk -v ts="$ts" -v ref="$ts_2020" 'BEGIN { print (ts > ref) ? "yes" : "no" }')
assert_eq "timestamp: after year 2020" "yes" "$awk_result"

ts2=$(_otel_timestamp_ns)
awk_result2=$(awk -v a="$ts2" -v b="$ts" 'BEGIN { print (a >= b) ? "yes" : "no" }')
assert_eq "timestamp: monotonically non-decreasing" "yes" "$awk_result2"

# =============================================================================
# SECTION: Severity Number Mapping
# =============================================================================
section "Severity Number Mapping"

assert_eq "severity: TRACE" "1"  "$(_otel_severity_number "TRACE")"
assert_eq "severity: trace" "1"  "$(_otel_severity_number "trace")"
assert_eq "severity: DEBUG" "5"  "$(_otel_severity_number "DEBUG")"
assert_eq "severity: INFO"  "9"  "$(_otel_severity_number "INFO")"
assert_eq "severity: WARN"  "13" "$(_otel_severity_number "WARN")"
assert_eq "severity: WARNING" "13" "$(_otel_severity_number "WARNING")"
assert_eq "severity: ERROR" "17" "$(_otel_severity_number "ERROR")"
assert_eq "severity: FATAL" "21" "$(_otel_severity_number "FATAL")"
assert_eq "severity: unknown" "0" "$(_otel_severity_number "CUSTOM")"

# =============================================================================
# SECTION: Log Record JSON
# =============================================================================
section "Log Record JSON"

record=$(_otel_log_record_json "INFO" "Test message" "key1=val1" "count=42")

assert_contains "log record: body"           '"stringValue":"Test message"'  "$record"
assert_contains "log record: severityText"   '"severityText":"INFO"'         "$record"
assert_contains "log record: severityNumber" '"severityNumber":9'            "$record"
assert_contains "log record: observedTime"   '"observedTimeUnixNano"'        "$record"
assert_contains "log record: timeUnixNano"   '"timeUnixNano"'                "$record"
assert_contains "log record: attr key1"      '"key":"key1"'                  "$record"
assert_contains "log record: attr count int" '"intValue":"42"'               "$record"
assert_contains "log record: dropped=0"      '"droppedAttributesCount":0'    "$record"

# Verify it is valid-looking JSON (starts with { ends with })
assert_matches "log record: starts with {"   '^\{' "$record"
assert_matches "log record: ends with }"     '\}$' "$record"

# Log record with message containing special chars
record2=$(_otel_log_record_json "ERROR" 'Error: "disk full" on /dev/sda1' "path=/dev/sda1")
assert_contains "log record: escaped quote in body" '\"disk full\"' "$record2"

# =============================================================================
# SECTION: Resource and Scope JSON
# =============================================================================
section "Resource and Scope JSON"

resource=$(_otel_resource_json)
assert_contains "resource: has attributes"          '"attributes"'           "$resource"
assert_contains "resource: service.name present"    '"service.name"'         "$resource"
assert_contains "resource: telemetry.sdk.name"      '"telemetry.sdk.name"'   "$resource"
assert_contains "resource: telemetry.sdk.language"  '"telemetry.sdk.language"' "$resource"
assert_contains "resource: sdk name is opentelemetry" '"opentelemetry"'      "$resource"
assert_contains "resource: language is shell"       '"shell"'                "$resource"
assert_contains "resource: droppedAttributesCount"  '"droppedAttributesCount":0' "$resource"

scope=$(_otel_scope_json)
assert_contains "scope: has name field"    '"name"'    "$scope"
assert_contains "scope: has version field" '"version"' "$scope"
assert_contains "scope: name is test-scope" "test-scope" "$scope"

# =============================================================================
# SECTION: Span Lifecycle
# =============================================================================
# IMPORTANT: otel_span_start MUST be called WITHOUT $() capture so that the
# global variables _OTEL_SPAN_ID and _OTEL_TRACE_ID are updated in the current
# shell. This is a fundamental shell constraint: $() runs in a subshell, and
# variable changes in a subshell do not propagate to the parent shell.
#
# Recommended pattern:
#   otel_span_start "my-op"           # updates _OTEL_SPAN_ID and _OTEL_TRACE_ID
#   my_span="$_OTEL_SPAN_ID"         # save before starting child spans
# =============================================================================
section "Span Lifecycle"

# Reset context from previous tests
_OTEL_TRACE_ID=""
_OTEL_SPAN_ID=""

# Start a root span (direct call — no subshell)
otel_span_start "root-span" "INTERNAL"
s1="$_OTEL_SPAN_ID"

assert_matches "span_start: span_id is 16-hex"  '^[0-9a-f]{16}$' "$s1"
assert_eq      "span_start: sets active span"   "$s1" "$_OTEL_SPAN_ID"
assert_nonempty "span_start: sets trace_id"     "$_OTEL_TRACE_ID"
root_trace_id="$_OTEL_TRACE_ID"

# Verify span state file
span_file="${_OTEL_TMPDIR}/spans/${s1}"
[ -f "$span_file" ] && _pass "span: state file created" || _fail "span: state file missing"
assert_eq "span: name field"    "root-span" "$(_otel_span_get "$s1" "NAME")"
assert_eq "span: kind INTERNAL=1" "1"       "$(_otel_span_get "$s1" "KIND")"
assert_nonempty "span: START_NS set"        "$(_otel_span_get "$s1" "START_NS")"

# Set attributes
otel_span_set_attr "$s1" "http.method"      "GET"
otel_span_set_attr "$s1" "http.status_code" "200"
otel_span_set_attr "$s1" "error"            "false"

attrs_raw=$(_otel_span_get "$s1" "ATTRS")
assert_contains "span attr: http.method present"  '"http.method"'       "$attrs_raw"
assert_contains "span attr: string GET"            '"stringValue":"GET"'  "$attrs_raw"
assert_contains "span attr: http.status_code int"  '"intValue":"200"'    "$attrs_raw"
assert_contains "span attr: error bool false"      '"boolValue":false'   "$attrs_raw"

# Add events
otel_span_add_event "$s1" "cache.miss" "key=user:42" "ttl=300"
events_raw=$(_otel_span_get "$s1" "EVENTS")
assert_contains "span event: name present"    '"name":"cache.miss"' "$events_raw"
assert_contains "span event: timeUnixNano"    '"timeUnixNano"'      "$events_raw"
assert_contains "span event: event attr key"  '"key":"key"'         "$events_raw"

# Start a child span — explicit parent_span_id, inherits trace_id
otel_span_start "child-span" "CLIENT" "$s1"
s2="$_OTEL_SPAN_ID"

assert_matches "child span: valid span_id"      '^[0-9a-f]{16}$' "$s2"
assert_eq "child span: parent is root"          "$s1" "$(_otel_span_get "$s2" "PARENT_SPAN_ID")"
assert_eq "child span: inherits trace_id"       "$root_trace_id" "$(_otel_span_get "$s2" "TRACE_ID")"
assert_eq "child span: kind CLIENT=3"           "3" "$(_otel_span_get "$s2" "KIND")"
assert_eq "child span: active span is child"    "$s2" "$_OTEL_SPAN_ID"

# End child first (normal nesting order — restores _OTEL_SPAN_ID to root)
otel_span_end "$s2" "OK"
assert_eq "after child end: active span is root"  "$s1" "$_OTEL_SPAN_ID"
[ ! -f "${_OTEL_TMPDIR}/spans/${s2}" ] && _pass "child span: file removed on end" \
    || _fail "child span: file not removed on end"

# Build and validate the span's OTLP JSON before ending root
span_json=$(_otel_span_to_otlp_json "$s1")
assert_contains "span json: has traceId"        '"traceId"'           "$span_json"
assert_contains "span json: has spanId"         '"spanId"'            "$span_json"
assert_contains "span json: has name"           '"name":"root-span"'  "$span_json"
assert_contains "span json: has startTime"      '"startTimeUnixNano"' "$span_json"
assert_contains "span json: has attributes"     '"attributes"'        "$span_json"
assert_contains "span json: has events"         '"events"'            "$span_json"
assert_contains "span json: has status"         '"status"'            "$span_json"
assert_contains "span json: has links"          '"links":[]'          "$span_json"

# End root span (restores _OTEL_SPAN_ID to "")
otel_span_end "$s1" "OK"
assert_empty "after root end: active span cleared" "$_OTEL_SPAN_ID"

# Error span
otel_span_start "error-op" "INTERNAL"
err_span="$_OTEL_SPAN_ID"
otel_span_end "$err_span" "ERROR" "something went wrong"
[ ! -f "${_OTEL_TMPDIR}/spans/${err_span}" ] && _pass "error span: cleaned up" \
    || _fail "error span: file not removed"

# =============================================================================
# SECTION: Context Propagation
# =============================================================================
section "Context Propagation"

# Set TRACEPARENT externally (as if from a parent process)
TEST_TRACE_ID="4bf92f3577b34da6a3ce929d0e0e4736"
TEST_SPAN_ID="00f067aa0ba902b7"
export TRACEPARENT="00-${TEST_TRACE_ID}-${TEST_SPAN_ID}-01"

# Reset context and re-extract
_OTEL_TRACE_ID=""
_OTEL_SPAN_ID=""
otel_context_extract

assert_eq "extract: trace_id from TRACEPARENT" "$TEST_TRACE_ID" "$_OTEL_TRACE_ID"
assert_eq "extract: span_id from TRACEPARENT"  "$TEST_SPAN_ID"  "$_OTEL_SPAN_ID"
assert_eq "extract: flags from TRACEPARENT"    "01"             "$_OTEL_TRACE_FLAGS"

# Test injection
_OTEL_TRACE_ID="aabbccddeeff00112233445566778899"
_OTEL_SPAN_ID="1122334455667788"
_OTEL_TRACE_FLAGS="01"
otel_context_inject
assert_eq "inject: TRACEPARENT set" \
    "00-aabbccddeeff00112233445566778899-1122334455667788-01" \
    "$TRACEPARENT"

# Reject invalid traceparent
unset TRACEPARENT
_OTEL_TRACE_ID=""
_OTEL_SPAN_ID=""
export TRACEPARENT="invalid-format"
otel_context_extract 2>/dev/null || true   # expected to fail — suppress non-zero exit for set -e
assert_empty "extract: rejects bad traceparent (trace_id empty)" "$_OTEL_TRACE_ID"

# All-zero trace ID should be rejected
export TRACEPARENT="00-00000000000000000000000000000000-00f067aa0ba902b7-01"
_OTEL_TRACE_ID=""
otel_context_extract 2>/dev/null || true   # expected to fail
assert_empty "extract: rejects all-zero trace_id" "$_OTEL_TRACE_ID"

unset TRACEPARENT
_OTEL_TRACE_ID=""
_OTEL_SPAN_ID=""

# =============================================================================
# SECTION: Metrics Accumulation
# =============================================================================
section "Metrics Accumulation"

mdir="${_OTEL_TMPDIR}/metrics"

# Counter: add values that should accumulate
otel_counter_add "test.requests" 5  "{req}" "method=GET"
otel_counter_add "test.requests" 3  "{req}" "method=GET"
otel_counter_add "test.requests" 12 "{req}" "method=POST"

# Find counter files
counter_get=$(find "$mdir" -name 'c_*' 2>/dev/null)
assert_nonempty "counter: files created" "$counter_get"

# Check accumulation for GET (5+3=8)
get_file=""
for f in "$mdir"/c_*; do
    [ -f "$f" ] || continue
    name_val=$(_otel_metric_read_field "$f" "NAME")
    attrs_val=$(_otel_metric_read_field "$f" "ATTRS")
    if printf '%s' "$attrs_val" | grep -q '"GET"'; then
        get_file="$f"
        break
    fi
done
if [ -n "$get_file" ]; then
    counter_val=$(_otel_metric_read_field "$get_file" "VALUE")
    assert_eq "counter: GET accumulated 5+3=8" "8" \
        "$(printf '%.0f' "$counter_val")"
else
    _fail "counter: GET counter file not found"
fi

# Gauge: set and update
otel_gauge_set "test.active_conns" 10 "{conns}" "pool=primary"
otel_gauge_set "test.active_conns" 7  "{conns}" "pool=primary"

gauge_file=""
for f in "$mdir"/g_*; do
    [ -f "$f" ] || continue
    gauge_file="$f"
    break
done
if [ -n "$gauge_file" ]; then
    gauge_val=$(_otel_metric_read_field "$gauge_file" "VALUE")
    assert_eq "gauge: value is last-set (7)" "7" "$gauge_val"
else
    _fail "gauge: no gauge file found"
fi

# Histogram: record samples
otel_histogram_record "test.latency" 0.050 "s" "method=GET"
otel_histogram_record "test.latency" 0.120 "s" "method=GET"
otel_histogram_record "test.latency" 0.350 "s" "method=GET"

histo_file=""
for f in "$mdir"/h_*; do
    [ -f "$f" ] || continue
    histo_file="$f"
    break
done
if [ -n "$histo_file" ]; then
    histo_count=$(_otel_metric_read_field "$histo_file" "COUNT")
    assert_eq "histogram: count=3" "3" "$histo_count"
    histo_sum=$(_otel_metric_read_field "$histo_file" "SUM")
    # 0.05 + 0.12 + 0.35 = 0.52
    sum_ok=$(awk -v s="$histo_sum" 'BEGIN { print (s > 0.5 && s < 0.55) ? "yes" : "no" }')
    assert_eq "histogram: sum ≈ 0.52" "yes" "$sum_ok"
    histo_min=$(_otel_metric_read_field "$histo_file" "MIN")
    min_ok=$(awk -v m="$histo_min" 'BEGIN { print (m > 0.04 && m < 0.06) ? "yes" : "no" }')
    assert_eq "histogram: min ≈ 0.05" "yes" "$min_ok"
    histo_max=$(_otel_metric_read_field "$histo_file" "MAX")
    max_ok=$(awk -v m="$histo_max" 'BEGIN { print (m > 0.3 && m < 0.4) ? "yes" : "no" }')
    assert_eq "histogram: max ≈ 0.35" "yes" "$max_ok"
    # Verify bucket counts have correct number of entries
    histo_bkts=$(_otel_metric_read_field "$histo_file" "BUCKET_COUNTS")
    bucket_count=$(printf '%s' "$histo_bkts" | awk '{print NF}')
    assert_eq "histogram: 16 buckets" "16" "$bucket_count"
else
    _fail "histogram: no histogram file found"
fi

# Validate metric JSON builders
if [ -n "$get_file" ]; then
    counter_json=$(_otel_counter_to_json "$get_file")
    assert_contains "counter json: name"                 '"name"'                  "$counter_json"
    assert_contains "counter json: sum"                  '"sum"'                   "$counter_json"
    assert_contains "counter json: aggregationTemporality=2" '"aggregationTemporality":2' "$counter_json"
    assert_contains "counter json: isMonotonic"          '"isMonotonic":true'      "$counter_json"
    assert_contains "counter json: startTimeUnixNano"    '"startTimeUnixNano"'     "$counter_json"
fi

if [ -n "$gauge_file" ]; then
    gauge_json=$(_otel_gauge_to_json "$gauge_file")
    assert_contains "gauge json: name"          '"name"'        "$gauge_json"
    assert_contains "gauge json: gauge field"   '"gauge"'       "$gauge_json"
    assert_contains "gauge json: dataPoints"    '"dataPoints"'  "$gauge_json"
fi

if [ -n "$histo_file" ]; then
    histo_json=$(_otel_histogram_to_json "$histo_file")
    assert_contains "histogram json: name"           '"name"'              "$histo_json"
    assert_contains "histogram json: histogram"      '"histogram"'         "$histo_json"
    assert_contains "histogram json: explicitBounds" '"explicitBounds"'    "$histo_json"
    assert_contains "histogram json: bucketCounts"   '"bucketCounts"'      "$histo_json"
    assert_contains "histogram json: count"          '"count"'             "$histo_json"
    assert_contains "histogram json: sum"            '"sum"'               "$histo_json"
    assert_contains "histogram json: temporality=2"  '"aggregationTemporality":2' "$histo_json"
fi

# =============================================================================
# SECTION: OTLP Endpoint Resolution
# =============================================================================
section "Endpoint Resolution"

# Default endpoint
unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT
ep=$(_otel_resolve_endpoint "logs")
assert_eq "endpoint: default logs" "http://localhost:4318/v1/logs" "$ep"

ep=$(_otel_resolve_endpoint "traces")
assert_eq "endpoint: default traces" "http://localhost:4318/v1/traces" "$ep"

ep=$(_otel_resolve_endpoint "metrics")
assert_eq "endpoint: default metrics" "http://localhost:4318/v1/metrics" "$ep"

# Custom base endpoint
export OTEL_EXPORTER_OTLP_ENDPOINT="http://collector.example.com:4318"
ep=$(_otel_resolve_endpoint "logs")
assert_eq "endpoint: custom base" "http://collector.example.com:4318/v1/logs" "$ep"

# Trailing slash stripped from base
export OTEL_EXPORTER_OTLP_ENDPOINT="http://collector.example.com:4318/"
ep=$(_otel_resolve_endpoint "logs")
assert_eq "endpoint: trailing slash stripped" "http://collector.example.com:4318/v1/logs" "$ep"

# Per-signal override (used as-is, no path appended)
export OTEL_EXPORTER_OTLP_LOGS_ENDPOINT="http://logs.example.com:4318/custom/path"
ep=$(_otel_resolve_endpoint "logs")
assert_eq "endpoint: per-signal override" "http://logs.example.com:4318/custom/path" "$ep"

# Reset
unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT

# =============================================================================
# SECTION: SDK Disabled
# =============================================================================
section "SDK Disabled"

# Test that otel_init with OTEL_SDK_DISABLED=true makes everything a no-op
(
    unset _OTEL_INITIALIZED _OTEL_SDK_DISABLED _OTEL_LOADED
    export OTEL_SDK_DISABLED=true
    export OTEL_SERVICE_NAME=disabled-test
    . "${REPO_DIR}/otel.sh"
    otel_init
    otel_log_info "This should be silently dropped"
    span_id=$(otel_span_start "noop-span")
    otel_span_end "$span_id"
    otel_counter_add "noop.counter" 1
    otel_flush
    # No files should exist in the temp dir (disabled SDK creates no temp dir)
    [ "$_OTEL_SDK_DISABLED" = "1" ] && exit 0 || exit 1
) && _pass "SDK disabled: all calls are no-ops" || _fail "SDK disabled: unexpected behavior"

# =============================================================================
# SECTION: Pure-shell internals (no python/perl/xxd, no forks on the hot path)
# =============================================================================
section "Pure-shell Internals"

# 1) The library must not call python, perl or xxd (comments are ignored).
_bad=$(grep -v '^[[:space:]]*#' "${REPO_DIR}/otel.sh" | grep -E '(^|[^A-Za-z_])(python3?|perl|xxd)[[:space:]]' )
assert_empty "library never invokes python/perl/xxd" "$_bad"

# 2) Escaping, base64, metric id and clock work with an EMPTY PATH, i.e. no external command is used.
_nofork=$(
    PATH=/nonexistent
    _otel_json_escape_v 'a"b\c'"$(printf '\001')"; _e="$_OTEL_ESC"
    _otel_hex_to_b64_v 0123456789abcdef;            _b="$_OTEL_B64"
    _otel_metric_id_v name '[]';                    _m="$_OTEL_MID"
    _otel_value_type_json_v 3.5;                    _v="$_OTEL_VAL"
    printf '%s|%s|%s|%s' "$_e" "$_b" "${#_m}" "$_v"
)
assert_eq "escape/b64/metric-id/value-type need no external commands" \
    'a\"b\\c\u0001|ASNFZ4mrze8=|20|{"doubleValue":3.5}' "$_nofork"

# 3) JSON escaping table
_esc() { _otel_json_escape "$1"; }
assert_eq "escape: plain unchanged"      'plain 10.0.0.1:80'  "$(_esc 'plain 10.0.0.1:80')"
assert_eq "escape: quote"                'q\"x'               "$(_esc 'q"x')"
assert_eq "escape: backslash"            'a\\b'               "$(_esc 'a\b')"
assert_eq "escape: trailing backslash"   'x\\'                "$(_esc 'x\')"
assert_eq "escape: mixed quote+backslash" 'a\\\"b'            "$(_esc 'a\"b')"
assert_eq "escape: newline/tab/CR"       'a\nb\tc\rd'         "$(_esc "$(printf 'a\nb\tc\rd')")"
assert_eq "escape: other control char"   'x\u0001\u001fy'     "$(_esc "x$(printf '\001\037')y")"
assert_eq "escape: UTF-8 passes through" 'héllo ✓'            "$(_esc 'héllo ✓')"
assert_eq "escape: empty"                ''                   "$(_esc '')"

# 4) base64 of hex (known vectors)
assert_eq "b64: 8 bytes"        'ASNFZ4mrze8='  "$(_otel_hex_to_b64 0123456789abcdef)"
assert_eq "b64: 1 byte"         '/w=='          "$(_otel_hex_to_b64 ff)"
assert_eq "b64: 2 bytes"        'Cv8='          "$(_otel_hex_to_b64 0aff)"
assert_eq "b64: 16 bytes"       'ABEiM0RVZneImaq7zN3u/w==' "$(_otel_hex_to_b64 00112233445566778899aabbccddeeff)"
assert_eq "b64: invalid hex returned as-is" 'zz'    "$(_otel_hex_to_b64 zz)"

# 5) value type detection (no grep)
assert_eq "type: int"        '{"intValue":"-12"}'        "$(_otel_value_type_json -12)"
assert_eq "type: float"      '{"doubleValue":1.5e3}'     "$(_otel_value_type_json 1.5e3)"
assert_eq "type: .5 is float" '{"doubleValue":.5}'       "$(_otel_value_type_json .5)"
assert_eq "type: 5. is string" '{"stringValue":"5."}'    "$(_otel_value_type_json 5.)"
assert_eq "type: 1.2.3 is string" '{"stringValue":"1.2.3"}' "$(_otel_value_type_json 1.2.3)"
assert_eq "type: bool"       '{"boolValue":true}'        "$(_otel_value_type_json true)"
assert_eq "type: empty"      '{"stringValue":""}'        "$(_otel_value_type_json '')"

# 6) severity (any case, numeric suffix)
assert_eq "severity: INFO"     "9"  "$(_otel_severity_number INFO)"
assert_eq "severity: Warning"  "13" "$(_otel_severity_number Warning)"
assert_eq "severity: error3"   "19" "$(_otel_severity_number error3)"
assert_eq "severity: unknown"  "0"  "$(_otel_severity_number bogus)"

# 7) metric id: stable, and distinct for distinct inputs
_otel_metric_id_v cpu '[{"a":1}]'; _id1="$_OTEL_MID"
_otel_metric_id_v cpu '[{"a":1}]'; _id2="$_OTEL_MID"
_otel_metric_id_v cpu '[{"a":2}]'; _id3="$_OTEL_MID"
_otel_metric_id_v cpux '[{"a":1}]'; _id4="$_OTEL_MID"
assert_eq  "metric id: stable"                    "$_id1" "$_id2"
assert_neq "metric id: differs on attrs"          "$_id1" "$_id3"
assert_neq "metric id: differs on name"           "$_id1" "$_id4"
assert_matches "metric id: 20 hex digits"         '^[0-9a-f]{20}$' "$_id1"

# 8) clock tiers: every available mode yields 19-digit, current, non-decreasing ns timestamps
_modes="date"
[ -n "${BASH_VERSION:-}" ] && _modes="$_modes seconds"
( printf -v _x '%(%s)T' -1 ) 2>/dev/null && _modes="$_modes printf"
[ -n "${EPOCHREALTIME:-}" ] && _modes="$_modes realtime"
[ -n "${ZSH_VERSION:-}" ] && _modes="date realtime"
for _m in $_modes; do
    _saved="$_OTEL_TS_MODE"; _OTEL_TS_MODE="$_m"; _OTEL_TS_LAST_SEC=0; _OTEL_TS_SEQ=0
    _otel_now_ns; _t1="$_OTEL_NOW_NS"; _otel_now_ns; _t2="$_OTEL_NOW_NS"; _otel_now_ns; _t3="$_OTEL_NOW_NS"
    _OTEL_TS_MODE="$_saved"
    assert_matches "clock[$_m]: 19 digits"  '^[0-9]{19}$' "$_t1"
    _wall=$(date +%s)
    _diff=$(( _t1 / 1000000000 - _wall )); [ "$_diff" -lt 0 ] && _diff=$(( -_diff ))
    [ "$_diff" -le 5 ] && _pass "clock[$_m]: within 5s of wall clock" || _fail "clock[$_m]: off by ${_diff}s"
    [ "$_t1" -lt "$_t2" ] && [ "$_t2" -lt "$_t3" ] && _pass "clock[$_m]: strictly increasing" \
        || _fail "clock[$_m]: not strictly increasing" "$_t1 < $_t2 < $_t3" "$_t1 $_t2 $_t3"
done

# 9) emulated precision (whole-second clock): same second -> +1us steps, new second -> reset
_saved="$_OTEL_TS_MODE"; _OTEL_TS_MODE="date"; _OTEL_TS_LAST_SEC=0; _OTEL_TS_SEQ=0
_otel_now_ns; _a="$_OTEL_NOW_NS"; _otel_now_ns; _b="$_OTEL_NOW_NS"
_OTEL_TS_MODE="$_saved"
if [ "$(( _a / 1000000000 ))" = "$(( _b / 1000000000 ))" ]; then
    assert_eq "emulated precision: +1us within the same second" "1000" "$(( _b - _a ))"
else
    _skip "emulated precision" "second rolled over between calls"
fi
assert_matches "emulated precision: ns part is microsecond-aligned" '000$' "$_b"

# 10) gauge: one state file, latest value wins, attrs preserved
_g_before=$(ls "${_OTEL_TMPDIR}/metrics" 2>/dev/null | grep -c '^g_')
otel_gauge_set "test.gauge" 1 "By" "conn=a" "n=1"
otel_gauge_set "test.gauge" 2 "By" "conn=a" "n=1"
otel_gauge_set "test.gauge" 9 "By" "conn=b" "n=2"
_g_after=$(ls "${_OTEL_TMPDIR}/metrics" 2>/dev/null | grep -c '^g_')
assert_eq "gauge: one file per distinct (name, attrs)" "2" "$(( _g_after - _g_before ))"
_gf=$(_otel_gauge_file "test.gauge" "$(_otel_kv_args_to_attrs_json conn=a n=1)")
assert_eq "gauge: latest value kept" "2" "$(_otel_metric_read_field "$_gf" VALUE)"
assert_contains "gauge: JSON has asInt" '"asInt":"2"' "$(_otel_gauge_to_json "$_gf")"

# 11) counter: integer fast path and float fallback
otel_counter_add "test.cnt.i" 5 "1" "k=v"; otel_counter_add "test.cnt.i" 7 "1" "k=v"
_cf=$(_otel_counter_file "test.cnt.i" "$(_otel_kv_args_to_attrs_json k=v)")
assert_eq "counter: integer sum" "12" "$(_otel_metric_read_field "$_cf" VALUE)"
otel_counter_add "test.cnt.f" 1.5 "1"; otel_counter_add "test.cnt.f" 2 "1"
_cf=$(_otel_counter_file "test.cnt.f" "$(_otel_kv_args_to_attrs_json)")
assert_eq "counter: float sum" "3.5" "$(_otel_metric_read_field "$_cf" VALUE)"
otel_counter_add "test.cnt.o" 08 "1"; otel_counter_add "test.cnt.o" 1 "1"
_cf=$(_otel_counter_file "test.cnt.o" "$(_otel_kv_args_to_attrs_json)")
assert_eq "counter: leading zero is not octal" "9" "$(_otel_metric_read_field "$_cf" VALUE)"

# =============================================================================
# SECTION: bash 3.x clock ($SECONDS), gauge_set_many, metrics flush
# =============================================================================
section "Seconds Clock"
if [ -n "${BASH_VERSION:-}" ]; then
    _saved="$_OTEL_TS_MODE"; _OTEL_TS_MODE="seconds"; _OTEL_SEC_BASE=""
    _otel_now_ns; _s1="$_OTEL_NOW_NS"
    _wall=$(date +%s); _d=$(( _s1 / 1000000000 - _wall )); [ "$_d" -lt 0 ] && _d=$(( -_d ))
    [ "$_d" -le 1 ] && _pass "seconds clock: matches date +%s" || _fail "seconds clock: off by ${_d}s"
    # script resets SECONDS: must re-sync immediately, not drift
    _OTEL_SEC_LAST=50; _OTEL_SEC_SYNC=50; SECONDS=0
    _otel_now_ns; _s2="$_OTEL_NOW_NS"
    _wall=$(date +%s); _d=$(( _s2 / 1000000000 - _wall )); [ "$_d" -lt 0 ] && _d=$(( -_d ))
    [ "$_d" -le 1 ] && _pass "seconds clock: re-syncs after SECONDS reset to 0" || _fail "seconds clock: off by ${_d}s after reset"
    # no fork between syncs: 200 calls take far less than 200 date forks would
    _t0=$SECONDS; _i=0; while [ "$_i" -lt 200 ]; do _i=$((_i+1)); _otel_now_ns; done
    [ $(( SECONDS - _t0 )) -le 1 ] && _pass "seconds clock: 200 calls in <=1s (no per-call fork)" || _fail "seconds clock: slow"
    _OTEL_TS_MODE="$_saved"
else
    _skip "seconds clock" "bash only"
fi

section "Gauge Set Many"
_gm() { printf '%s\t%s\t%s\t%s\t%s\n' "$@"; }
{
  _gm tcp.rtt 12 ms peer=a:1 proc=x
  _gm tcp.cwnd 10 "" peer=a:1 proc=x          # empty unit -> "1"
  printf '# a comment\n\n'
  printf 'bad-line-no-value\n'
  _gm 'tcp.rtt' 99 ms peer=b:2 proc=x
} | otel_gauge_set_many 2>"${TMPDIR:-/tmp}/gm.err"
_gm_err=$(cat "${TMPDIR:-/tmp}/gm.err"); rm -f "${TMPDIR:-/tmp}/gm.err"
assert_contains "gauge_many: malformed line warned" "malformed" "$_gm_err"
_a=$(_otel_kv_args_to_attrs_json peer=a:1 proc=x)
_f1=$(_otel_gauge_file tcp.rtt  "$_a"); _f2=$(_otel_gauge_file tcp.cwnd "$_a")
_f3=$(_otel_gauge_file tcp.rtt  "$(_otel_kv_args_to_attrs_json peer=b:2 proc=x)")
assert_eq "gauge_many: value stored"             "12" "$(_otel_metric_read_field "$_f1" VALUE)"
assert_eq "gauge_many: empty unit defaults to 1" "1"  "$(_otel_metric_read_field "$_f2" UNIT)"
assert_eq "gauge_many: other attrs -> other series" "99" "$(_otel_metric_read_field "$_f3" VALUE)"
# same file content as the single-call API (apart from the timestamp)
otel_gauge_set tcp.rtt 12 ms peer=a:1 proc=x
assert_eq "gauge_many: same series as otel_gauge_set" "12" "$(_otel_metric_read_field "$_f1" VALUE)"
assert_eq "gauge_many: attrs memo does not leak between series" \
    "$(_otel_metric_read_field "$_f1" ATTRS)" "$_a"

section "Metrics Flush"
_MF_DIR=$(mktemp -d "${TMPDIR:-/tmp}/otel_mflush_XXXXXX")
mkdir -p "${_MF_DIR}/bin"
cat > "${_MF_DIR}/bin/curl" <<'STUB'
#!/bin/sh
cfg=""; f=""
while [ $# -gt 0 ]; do case "$1" in --config) cfg="$2";; --data-binary) f="${2#@}";; esac; shift; done
if grep -q 'v1/metrics' "$cfg"; then
    # Count Metric objects by their "unit" field: present exactly once per
    # Metric (gauge/sum/histogram) in both the per-file and fifo-aggregator
    # serializers, unlike "description" which the fifo aggregator omits
    # when empty (both are valid OTLP: description defaults to "" and a
    # default-valued proto3 field may be omitted in JSON).
    echo "metrics $(grep -o '"unit":' "$f" | wc -l | tr -d ' ')" >> "$CURL_LOG"
else
    echo "logs $(grep -o '"timeUnixNano"' "$f" | wc -l | tr -d ' ')" >> "$CURL_LOG"
fi
STUB
chmod +x "${_MF_DIR}/bin/curl"
_mf() {  # run "$1" in a fresh initialized shell with stub curl; echo the metrics POST sizes
    : > "${_MF_DIR}/log"
    (
        export PATH="${_MF_DIR}/bin:$PATH" CURL_LOG="${_MF_DIR}/log"
        export OTEL_SERVICE_NAME=mf-test OTEL_METRICS_EXPORTER=otlp OTEL_LOGS_EXPORTER=none
        unset _OTEL_LOADED _OTEL_INITIALIZED
        . "${REPO_DIR}/otel.sh"
        otel_init
        eval "$1"
        _otel_shutdown() { :; }     # the tests call _otel_metrics_flush themselves; no extra exit flush
    ) >/dev/null 2>&1
    grep '^metrics' "${_MF_DIR}/log" | awk '{printf "%s ", $2}'
}
assert_eq "flush: gauge sent once, then nothing, then again after an update (+counter)" "1 2 1 " \
    "$(_mf 'otel_gauge_set g 1; _otel_metrics_flush; _otel_metrics_flush; otel_gauge_set g 2; otel_counter_add c 1; _otel_metrics_flush; _otel_metrics_flush')"
assert_eq "flush: updated gauge + counter in one request, stale gauge dropped" "2 1 " \
    "$(_mf 'otel_gauge_set g 1; otel_counter_add c 1; _otel_metrics_flush; _otel_metrics_flush' | tr -s ' ' | sed 's/ *$/ /')"
assert_eq "flush: OTEL_SHELL_GAUGE_KEEP re-exports gauges" "1 1 " \
    "$(OTEL_SHELL_GAUGE_KEEP=true _mf 'otel_gauge_set g 1; _otel_metrics_flush; _otel_metrics_flush' | tr -s ' ')"
assert_eq "flush: chunked by OTEL_SHELL_METRICS_MAX_BATCH (5 series, max 2)" "2 2 1 " \
    "$(OTEL_SHELL_METRICS_MAX_BATCH=2 _mf 'for i in 1 2 3 4 5; do otel_gauge_set g$i $i; done; _otel_metrics_flush')"
assert_eq "flush: non-numeric gauge value is skipped, others exported" "1 " \
    "$(_mf 'otel_gauge_set bad not-a-number; otel_gauge_set ok 3; _otel_metrics_flush')"
assert_eq "flush: histogram exported" "1 " \
    "$(_mf 'otel_histogram_record h 5 ms; otel_histogram_record h 50 ms; _otel_metrics_flush')"

# Daemon exports metrics on OTEL_METRIC_EXPORT_INTERVAL (not only at exit)
: > "${_MF_DIR}/log"
(
    export PATH="${_MF_DIR}/bin:$PATH" CURL_LOG="${_MF_DIR}/log"
    export OTEL_SERVICE_NAME=mf-test OTEL_METRICS_EXPORTER=otlp OTEL_LOGS_EXPORTER=none
    export OTEL_SHELL_BATCH_MODE=true OTEL_METRIC_EXPORT_INTERVAL=2000
    unset _OTEL_LOADED _OTEL_INITIALIZED
    . "${REPO_DIR}/otel.sh"
    otel_init
    otel_gauge_set periodic 7
    sleep 4
    cp "${_MF_DIR}/log" "${_MF_DIR}/mid"        # what had been exported BEFORE exit
) >/dev/null 2>&1
assert_eq "daemon: metrics exported on the metric interval, before exit" "metrics 1" "$(cat "${_MF_DIR}/mid" | tr '\n' ' ' | sed 's/ *$//')"
[ -n "${ZSH_VERSION:-}" ] && sleep 2
rm -rf "$_MF_DIR"

# =============================================================================
# SECTION: Batch Processor (spool + background daemon)
# Uses a stub `curl` on PATH that appends "<seconds> <record-count>" per POST.
# =============================================================================
section "Batch Processor"

_BT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/otel_batchtest_XXXXXX")
mkdir -p "${_BT_DIR}/bin"
cat > "${_BT_DIR}/bin/curl" <<'STUB'
#!/bin/sh
f=""; while [ $# -gt 0 ]; do [ "$1" = "--data-binary" ] && f="${2#@}"; shift; done
n=$(grep -o '"timeUnixNano"' "$f" | wc -l | tr -d ' ')
echo "$n" >> "$CURL_LOG"
STUB
chmod +x "${_BT_DIR}/bin/curl"

_bt_run() {  # $1=count $2=sleep-after-logging; env passed through
    (
        export PATH="${_BT_DIR}/bin:$PATH" CURL_LOG="${_BT_DIR}/curl.log"
        export OTEL_SERVICE_NAME=batch-test OTEL_SHELL_BATCH_MODE=true OTEL_LOGS_EXPORTER=otlp
        unset _OTEL_LOADED _OTEL_INITIALIZED
        . "${REPO_DIR}/otel.sh"
        otel_init
        i=0; while [ "$i" -lt "$1" ]; do i=$((i+1)); otel_log_info "line $i"; done
        sleep "$2"
        _BT_MID=$(cat "$CURL_LOG" 2>/dev/null | tr '\n' ' ')
        echo "$_BT_MID" > "${_BT_DIR}/mid"
    )
    # zsh runs no exit hook for a ( subshell ); the daemon drains within ~1s of parent exit
    [ -n "${ZSH_VERSION:-}" ] && sleep 2
    return 0
}

# 1) Count trigger: 10 records, batch size 5, long interval -> exported by daemon before exit
: > "${_BT_DIR}/curl.log"
OTEL_BLRP_MAX_EXPORT_BATCH_SIZE=5 OTEL_BLRP_SCHEDULE_DELAY=60000 _bt_run 10 3
assert_eq "batch: count trigger exports full batches before exit" "5 5 " "$(cat "${_BT_DIR}/mid")"

# 2) Interval trigger: 3 records, big batch size, 2s interval -> exported before exit
: > "${_BT_DIR}/curl.log"
OTEL_BLRP_MAX_EXPORT_BATCH_SIZE=100 OTEL_BLRP_SCHEDULE_DELAY=2000 _bt_run 3 4
assert_eq "batch: interval trigger exports partial batch" "3 " "$(cat "${_BT_DIR}/mid")"

# 3) Exit flush: nothing triggers before exit, EXIT trap must send everything
: > "${_BT_DIR}/curl.log"
OTEL_BLRP_MAX_EXPORT_BATCH_SIZE=100 OTEL_BLRP_SCHEDULE_DELAY=60000 _bt_run 7 0
assert_eq "batch: nothing exported early" "" "$(cat "${_BT_DIR}/mid" | tr -d ' ')"
assert_eq "batch: exit flush sends all records" "7" "$(awk '{s+=$1} END{print s}' "${_BT_DIR}/curl.log")"

# 4) Writers in subshells (pipeline) don't lose records
: > "${_BT_DIR}/curl.log"
(
    export PATH="${_BT_DIR}/bin:$PATH" CURL_LOG="${_BT_DIR}/curl.log"
    export OTEL_SERVICE_NAME=batch-test OTEL_SHELL_BATCH_MODE=true OTEL_LOGS_EXPORTER=otlp OTEL_BLRP_SCHEDULE_DELAY=60000
    unset _OTEL_LOADED _OTEL_INITIALIZED
    . "${REPO_DIR}/otel.sh"
    otel_init
    printf 'a\nb\nc\nd\n' | while read -r l; do otel_log_info "$l"; done
)
[ -n "${ZSH_VERSION:-}" ] && sleep 2
assert_eq "batch: records from pipeline subshells all delivered" "4" "$(awk '{s+=$1} END{print s}' "${_BT_DIR}/curl.log")"

rm -rf "$_BT_DIR"

# =============================================================================
# Summary
# =============================================================================
printf '\n\033[1m=== Results ===\033[0m\n'
printf 'Passed: \033[32m%d\033[0m\n' "$_T_PASS"
printf 'Failed: \033[31m%d\033[0m\n' "$_T_FAIL"
[ "$_T_SKIP" -gt 0 ] && printf 'Skipped: \033[33m%d\033[0m\n' "$_T_SKIP"
printf '\n'

if [ "$_T_FAIL" -eq 0 ]; then
    printf '\033[32mAll tests passed.\033[0m\n'
    exit 0
else
    printf '\033[31m%d test(s) failed.\033[0m\n' "$_T_FAIL"
    exit 1
fi
