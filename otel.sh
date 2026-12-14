#!/usr/bin/env bash
# =============================================================================
# otel.sh — OpenTelemetry Shell SDK v0.1.0
#
# Implements the OpenTelemetry API for shell scripts using OTLP/HTTP JSON.
# Compatible with: bash 3.2+, bash 4.x, zsh 5+
# Protocol:       OTLP/HTTP JSON (Content-Type: application/json)
# Dependencies:   curl, awk, sed, mktemp, openssl or /dev/urandom
# Optional:       python3 (nanosecond timestamps on macOS, robust JSON escaping)
#                 xxd (spec-compliant base64 encoding of trace/span IDs)
#
# Usage:
#   . /path/to/otel.sh
#   export OTEL_SERVICE_NAME="my-service"
#   export OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318"
#   otel_init
#   otel_log_info "Hello from shell!" "version=1.0" "env=prod"
#   span_id=$(otel_span_start "my-operation")
#   otel_span_end "$span_id" "OK"
#   otel_flush  # also called automatically on EXIT
#
# Supported OTEL_ environment variables: see otel_init() below.
# =============================================================================

# ── Load Guard ────────────────────────────────────────────────────────────────
[ "${_OTEL_LOADED:-}" = "1" ] && return 0
_OTEL_LOADED=1

# ── Version and SDK Constants ─────────────────────────────────────────────────
_OTEL_VERSION="0.1.0"
_OTEL_SDK_NAME="opentelemetry"
_OTEL_SDK_LANGUAGE="shell"
_OTEL_DEFAULT_SCOPE="io.opentelemetry.shell"
_OTEL_DEFAULT_ENDPOINT="http://localhost:4318"
# Default explicit histogram bucket boundaries (milliseconds-agnostic generic set)
_OTEL_HISTO_BOUNDS="0 5 10 25 50 75 100 250 500 750 1000 2500 5000 7500 10000"
_OTEL_HISTO_NBUCKETS=16   # len(bounds)+1

# ── Shell Detection ───────────────────────────────────────────────────────────
if [ -n "${ZSH_VERSION:-}" ]; then
    _OTEL_SHELL="zsh"
elif [ -n "${BASH_VERSION:-}" ]; then
    _OTEL_SHELL="bash"
else
    _OTEL_SHELL="sh"
fi

# ── Internal State ────────────────────────────────────────────────────────────
_OTEL_INITIALIZED=0
_OTEL_TMPDIR=""
_OTEL_BG_PID=""
_OTEL_TRACE_ID=""
_OTEL_SPAN_ID=""        # currently active span
_OTEL_TRACE_FLAGS="01"
_OTEL_SPOOL=""          # spool dir: one file per queued log record (batch mode)

# ── Runtime Configuration ─────────────────────────────────────────────────────
_OTEL_SDK_DISABLED=0
_OTEL_SERVICE_NAME="unknown_service"
_OTEL_RESOURCE_ATTRS_JSON="[]"
_OTEL_SCOPE_NAME="$_OTEL_DEFAULT_SCOPE"
_OTEL_SCOPE_VERSION="$_OTEL_VERSION"
_OTEL_LOGS_EXPORTER="otlp"
_OTEL_TRACES_EXPORTER="otlp"
_OTEL_METRICS_EXPORTER="otlp"
_OTEL_TIMEOUT_S=10
_OTEL_COMPRESSION=""
_OTEL_BATCH_MODE=0
_OTEL_BATCH_INTERVAL_S=5
_OTEL_MAX_QUEUE_SIZE=2048
_OTEL_MAX_BATCH_SIZE=512
_OTEL_LOG_LEVEL_INT=2   # 1=debug, 2=info, 3=warn, 4=error
_OTEL_ATTR_COUNT_LIMIT=128

# =============================================================================
# SECTION 1: Platform Utilities
# =============================================================================

_otel_cmd_available() { command -v "$1" >/dev/null 2>&1; }

_otel_is_true() {
    # Only the case-insensitive string "true" is truthy (per OTel spec)
    local v
    v=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
    [ "$v" = "true" ]
}

_otel_lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

_otel_debug() {
    [ "$_OTEL_LOG_LEVEL_INT" -le 1 ] && printf '[otel:debug] %s\n' "$*" >&2
    return 0
}

_otel_warn() { printf '[otel:warn] %s\n' "$*" >&2; }

_otel_timestamp_ns() {
    # Returns nanoseconds-since-epoch as a string (no trailing newline guaranteed)
    if [ "$_OTEL_SHELL" = "zsh" ]; then
        # zsh: EPOCHREALTIME gives microsecond precision ("1700000000.123456")
        zmodload zsh/datetime 2>/dev/null || true
        local epoch="$EPOCHREALTIME"
        local secs="${epoch%%.*}"
        local frac="${epoch##*.}"
        # Pad frac to 9 digits for nanoseconds
        while [ "${#frac}" -lt 9 ]; do frac="${frac}0"; done
        printf '%s%s' "$secs" "${frac%"${frac#?????????}"}"  # first 9 chars
        return
    fi
    # GNU date (%N = nanoseconds — not available on macOS)
    if _otel_cmd_available date; then
        local ts
        ts=$(date '+%s%N' 2>/dev/null)
        case "$ts" in
            *N|*n) ;;   # macOS: %N not supported, fell through as literal 'N'
            *) printf '%s' "$ts"; return ;;
        esac
    fi
    # python3 fallback (handles macOS)
    if _otel_cmd_available python3; then
        python3 -c 'import time; print(int(time.time_ns()), end="")'
        return
    fi
    # perl fallback
    if _otel_cmd_available perl; then
        perl -e 'use Time::HiRes qw(time); printf "%d", time()*1e9'
        return
    fi
    # Second-precision last resort
    printf '%s000000000' "$(date +%s)"
}

_otel_gen_trace_id() {
    # 32-char lowercase hex (16 random bytes)
    if _otel_cmd_available openssl; then
        openssl rand -hex 16
        return
    fi
    if [ -r /dev/urandom ]; then
        od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; printf '\n'
        return
    fi
    # Weak fallback: not cryptographically random but functionally unique
    printf '%016x%016x' "$(date +%s)" "$$"
}

_otel_gen_span_id() {
    # 16-char lowercase hex (8 random bytes)
    if _otel_cmd_available openssl; then
        openssl rand -hex 8
        return
    fi
    if [ -r /dev/urandom ]; then
        od -An -tx1 -N8 /dev/urandom | tr -d ' \n'; printf '\n'
        return
    fi
    printf '%016x' "$(($(date +%s) ^ $$))"
}

_otel_hex_to_b64() {
    # Convert hex string to base64 (OTLP JSON spec requires base64 for bytes fields)
    local hex="$1"
    if _otel_cmd_available xxd; then
        printf '%s' "$hex" | xxd -r -p | base64 | tr -d '\n'
        return
    fi
    if _otel_cmd_available python3; then
        python3 -c "import base64; print(base64.b64encode(bytes.fromhex('${hex}')).decode(), end='')"
        return
    fi
    # Fallback: return hex (some collectors accept hex strings)
    printf '%s' "$hex"
}

_otel_metric_id() {
    # Stable ID for a unique (name, attrs_json) combination using cksum
    printf '%s' "${1}${2}" | cksum | awk '{printf "%010d", $1}'
}

# =============================================================================
# SECTION 2: JSON Utilities
# =============================================================================

_otel_json_escape() {
    # Escape a string for safe inclusion as a JSON string value.
    # The result does NOT include surrounding quotes.
    local str="$1"
    if _otel_cmd_available python3; then
        # python3 produces fully spec-compliant JSON string escaping
        printf '%s' "$str" | python3 -c \
            'import sys, json; sys.stdout.write(json.dumps(sys.stdin.read())[1:-1])'
        return
    fi
    # awk-based fallback: handles the most critical characters
    # Process line-by-line; reconstruct embedded newlines as \n
    printf '%s' "$str" | awk '
        { gsub(/\\/, "\\\\")   # backslash must be first
          gsub(/"/, "\\\"")
          if (NR > 1) printf "\\n"
          printf "%s", $0 }' \
    | sed "s/$(printf '\t')/\\\\t/g; s/$(printf '\r')/\\\\r/g"
}

_otel_value_type_json() {
    # Convert a value string to an OTLP AnyValue JSON object.
    # Auto-detects type: bool → boolValue, integer → intValue,
    # float → doubleValue, everything else → stringValue
    local v="$1"
    case "$v" in
        true|false)
            printf '{"boolValue":%s}' "$v"
            ;;
        "")
            printf '{"stringValue":""}'
            ;;
        *)
            if printf '%s' "$v" | grep -qE '^-?[0-9]+$'; then
                # 64-bit integers must be quoted in OTLP JSON
                printf '{"intValue":"%s"}' "$v"
            elif printf '%s' "$v" | grep -qE '^-?[0-9]*\.[0-9]+([eE][+-]?[0-9]+)?$'; then
                printf '{"doubleValue":%s}' "$v"
            else
                printf '{"stringValue":"%s"}' "$(_otel_json_escape "$v")"
            fi
            ;;
    esac
}

_otel_attr_json() {
    # Build a single OTLP attribute: {"key":"...","value":{...}}
    local key="$1" value="$2"
    printf '{"key":"%s","value":%s}' "$(_otel_json_escape "$key")" \
        "$(_otel_value_type_json "$value")"
}

_otel_kv_args_to_attrs_json() {
    # Convert "key=value" arguments to a JSON array of OTLP attribute objects.
    # Values are type-detected. At most _OTEL_ATTR_COUNT_LIMIT attributes.
    local result="[" first=1 count=0 arg key value
    for arg in "$@"; do
        [ "$count" -ge "$_OTEL_ATTR_COUNT_LIMIT" ] && break
        key="${arg%%=*}"
        value="${arg#*=}"
        [ -z "$key" ] && continue
        [ "$first" = "1" ] || result="${result},"
        result="${result}$(_otel_attr_json "$key" "$value")"
        first=0
        count=$((count + 1))
    done
    printf '%s]' "$result"
}

# =============================================================================
# SECTION 3: Resource and Scope JSON Builders
# =============================================================================

_otel_resource_json() {
    printf '{"attributes":%s,"droppedAttributesCount":0}' "$_OTEL_RESOURCE_ATTRS_JSON"
}

_otel_scope_json() {
    printf '{"name":"%s","version":"%s"}' \
        "$(_otel_json_escape "$_OTEL_SCOPE_NAME")" \
        "$(_otel_json_escape "$_OTEL_SCOPE_VERSION")"
}

_otel_build_resource_attrs() {
    # Build the resource attribute JSON array from service name, SDK info, and
    # OTEL_RESOURCE_ATTRIBUTES. Stores result in _OTEL_RESOURCE_ATTRS_JSON.
    local attrs="["
    local first=1

    _append_attr() {
        local k="$1" v="$2"
        [ "$first" = "1" ] || attrs="${attrs},"
        attrs="${attrs}$(_otel_attr_json "$k" "$v")"
        first=0
    }

    _append_attr "service.name" "$_OTEL_SERVICE_NAME"
    _append_attr "telemetry.sdk.name" "$_OTEL_SDK_NAME"
    _append_attr "telemetry.sdk.language" "$_OTEL_SDK_LANGUAGE"
    _append_attr "telemetry.sdk.version" "$_OTEL_VERSION"

    # Parse OTEL_RESOURCE_ATTRIBUTES (key1=val1,key2=val2 format)
    if [ -n "${OTEL_RESOURCE_ATTRIBUTES:-}" ]; then
        local old_ifs="$IFS" ra_pair ra_key ra_val
        IFS=","
        for ra_pair in ${OTEL_RESOURCE_ATTRIBUTES}; do
            IFS="$old_ifs"
            ra_key="${ra_pair%%=*}"
            ra_val="${ra_pair#*=}"
            # OTEL_SERVICE_NAME takes precedence over OTEL_RESOURCE_ATTRIBUTES
            [ "$ra_key" = "service.name" ] && { IFS=","; continue; }
            [ -n "$ra_key" ] && _append_attr "$ra_key" "$ra_val"
            IFS=","
        done
        IFS="$old_ifs"
    fi

    unset -f _append_attr 2>/dev/null || true
    _OTEL_RESOURCE_ATTRS_JSON="${attrs}]"
}

# =============================================================================
# SECTION 4: HTTP Transport
# =============================================================================

_otel_resolve_endpoint() {
    # Resolve signal-specific OTLP/HTTP endpoint.
    # Per spec: per-signal endpoint overrides use the URL as-is (no path append).
    # The base OTEL_EXPORTER_OTLP_ENDPOINT gets /v1/<signal> appended.
    local signal="$1"
    local per_signal_ep=""

    case "$signal" in
        logs)    per_signal_ep="${OTEL_EXPORTER_OTLP_LOGS_ENDPOINT:-}" ;;
        traces)  per_signal_ep="${OTEL_EXPORTER_OTLP_TRACES_ENDPOINT:-}" ;;
        metrics) per_signal_ep="${OTEL_EXPORTER_OTLP_METRICS_ENDPOINT:-}" ;;
    esac

    if [ -n "$per_signal_ep" ]; then
        printf '%s' "$per_signal_ep"
        return
    fi

    local base="${OTEL_EXPORTER_OTLP_ENDPOINT:-$_OTEL_DEFAULT_ENDPOINT}"
    printf '%s/v1/%s' "${base%/}" "$signal"
}

_otel_parse_headers_to_curl_config() {
    # Parse OTEL_EXPORTER_OTLP_HEADERS (and per-signal override) into curl config
    # file lines. Outputs: header = "key: value" lines.
    local signal="$1"
    local base_hdrs="${OTEL_EXPORTER_OTLP_HEADERS:-}"
    local sig_hdrs=""

    case "$signal" in
        logs)    sig_hdrs="${OTEL_EXPORTER_OTLP_LOGS_HEADERS:-}" ;;
        traces)  sig_hdrs="${OTEL_EXPORTER_OTLP_TRACES_HEADERS:-}" ;;
        metrics) sig_hdrs="${OTEL_EXPORTER_OTLP_METRICS_HEADERS:-}" ;;
    esac

    # Per-signal headers override (replace, not merge) base headers per spec
    local headers="${sig_hdrs:-$base_hdrs}"
    [ -z "$headers" ] && return 0

    local old_ifs="$IFS" pair hkey hval
    IFS=","
    for pair in $headers; do
        IFS="$old_ifs"
        hkey="${pair%%=*}"
        hval="${pair#*=}"
        [ -n "$hkey" ] && printf 'header = "%s: %s"\n' "$hkey" "$hval"
        IFS=","
    done
    IFS="$old_ifs"
}

_otel_http_post() {
    # POST a JSON payload to an OTLP/HTTP endpoint using curl config file method.
    # Args: signal (logs|traces|metrics), payload (JSON string)
    # Returns 0 on success, 1 on failure.
    local signal="$1"
    local payload="$2"

    local endpoint
    endpoint=$(_otel_resolve_endpoint "$signal")

    # Write payload to a temp file to avoid shell quoting issues with special chars
    local tmp_payload="${_OTEL_TMPDIR}/pay_${signal}_$$"
    local tmp_cfg="${_OTEL_TMPDIR}/cfg_${signal}_$$"

    printf '%s' "$payload" > "$tmp_payload" || { _otel_warn "Cannot write payload"; return 1; }

    # Build curl config file
    {
        printf 'silent\n'
        printf 'show-error\n'
        printf 'max-time = "%s"\n' "$_OTEL_TIMEOUT_S"
        printf 'request = "POST"\n'
        printf 'header = "Content-Type: application/json"\n'
        printf 'header = "User-Agent: OTel-OTLP-Shell/%s"\n' "$_OTEL_VERSION"
        printf 'url = "%s"\n' "$endpoint"

        _otel_parse_headers_to_curl_config "$signal"

        # TLS options
        [ -n "${OTEL_EXPORTER_OTLP_CERTIFICATE:-}" ] && \
            printf 'cacert = "%s"\n' "$OTEL_EXPORTER_OTLP_CERTIFICATE"
        [ -n "${OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE:-}" ] && \
            printf 'cert = "%s"\n' "$OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE"
        [ -n "${OTEL_EXPORTER_OTLP_CLIENT_KEY:-}" ] && \
            printf 'key = "%s"\n' "$OTEL_EXPORTER_OTLP_CLIENT_KEY"

        # Compression (gzip): curl will compress the body
        [ "$_OTEL_COMPRESSION" = "gzip" ] && printf 'compressed\n'
    } > "$tmp_cfg"

    local response exit_code
    response=$(curl --config "$tmp_cfg" --data-binary "@${tmp_payload}" 2>&1)
    exit_code=$?

    rm -f "$tmp_payload" "$tmp_cfg"

    if [ "$exit_code" -ne 0 ]; then
        _otel_warn "OTLP export (${signal}) failed [curl exit ${exit_code}]: ${response}"
        return 1
    fi
    _otel_debug "OTLP export (${signal}) OK: ${response}"
    return 0
}

_otel_http_post_with_retry() {
    # Wrap _otel_http_post with simple exponential backoff retry (3 attempts).
    local signal="$1" payload="$2"
    local attempt=1 max=3 wait=1

    while [ "$attempt" -le "$max" ]; do
        if _otel_http_post "$signal" "$payload"; then
            return 0
        fi
        attempt=$((attempt + 1))
        [ "$attempt" -le "$max" ] && sleep "$wait" && wait=$((wait * 2))
    done
    return 1
}

_otel_console_export() {
    # Console exporter: prints JSON payload to stderr (human-readable).
    local signal="$1" payload="$2"
    printf '[otel:%s] %s\n' "$signal" "$payload" >&2
}

_otel_do_export() {
    # Route a payload to the configured exporter for the given signal.
    local signal="$1" payload="$2"
    case "$signal" in
        logs)    local exporter="$_OTEL_LOGS_EXPORTER" ;;
        traces)  local exporter="$_OTEL_TRACES_EXPORTER" ;;
        metrics) local exporter="$_OTEL_METRICS_EXPORTER" ;;
        *)       local exporter="none" ;;
    esac

    case "$exporter" in
        otlp)    _otel_http_post_with_retry "$signal" "$payload" ;;
        console) _otel_console_export "$signal" "$payload" ;;
        none)    _otel_debug "Exporter=none; dropping ${signal} payload" ;;
        *)       _otel_warn "Unknown exporter '${exporter}' for ${signal}" ;;
    esac
}

# =============================================================================
# SECTION 5: Log API
# =============================================================================

_otel_severity_number() {
    # Map severity text to OTel SeverityNumber (canonical values).
    case "$(_otel_lowercase "$1")" in
        trace|trace1) printf '1' ;;
        trace2)       printf '2' ;;
        trace3)       printf '3' ;;
        trace4)       printf '4' ;;
        debug|debug1) printf '5' ;;
        debug2)       printf '6' ;;
        debug3)       printf '7' ;;
        debug4)       printf '8' ;;
        info|info1)   printf '9' ;;
        info2)        printf '10' ;;
        info3)        printf '11' ;;
        info4)        printf '12' ;;
        warn|warning|warn1) printf '13' ;;
        warn2)        printf '14' ;;
        warn3)        printf '15' ;;
        warn4)        printf '16' ;;
        error|error1) printf '17' ;;
        error2)       printf '18' ;;
        error3)       printf '19' ;;
        error4)       printf '20' ;;
        fatal|fatal1) printf '21' ;;
        fatal2)       printf '22' ;;
        fatal3)       printf '23' ;;
        fatal4)       printf '24' ;;
        *)            printf '0'  ;;
    esac
}

_otel_log_record_json() {
    # Build a single OTLP log record JSON object.
    # Args: severity_text message [key=value ...]
    local severity_text="$1" message="$2"
    shift 2

    local ts obsv_ts severity_num attrs_json
    ts=$(_otel_timestamp_ns)
    obsv_ts="$ts"
    severity_num=$(_otel_severity_number "$severity_text")
    attrs_json=$(_otel_kv_args_to_attrs_json "$@")

    local body_json
    body_json=$(printf '{"stringValue":"%s"}' "$(_otel_json_escape "$message")")

    local record
    record=$(printf \
        '{"timeUnixNano":"%s","observedTimeUnixNano":"%s","severityNumber":%s,"severityText":"%s","body":%s,"attributes":%s,"droppedAttributesCount":0' \
        "$ts" "$obsv_ts" "$severity_num" \
        "$(_otel_json_escape "$severity_text")" \
        "$body_json" "$attrs_json")

    # Inject trace/span context if an active span exists
    if [ -n "$_OTEL_TRACE_ID" ] && [ -n "$_OTEL_SPAN_ID" ]; then
        local trace_b64 span_b64
        trace_b64=$(_otel_hex_to_b64 "$_OTEL_TRACE_ID")
        span_b64=$(_otel_hex_to_b64 "$_OTEL_SPAN_ID")
        local flags_dec
        flags_dec=$((16#${_OTEL_TRACE_FLAGS}))
        record="${record},\"traceId\":\"${trace_b64}\",\"spanId\":\"${span_b64}\",\"flags\":${flags_dec}"
    fi

    printf '%s}' "$record"
}

_otel_spool_count() {
    # Number of queued (complete) records in the spool. Hidden temp files are ignored.
    ls "$_OTEL_SPOOL" 2>/dev/null | wc -l | tr -d ' '
}

_otel_spool_enqueue() {
    # Atomically queue one log record (write temp file, then rename into place).
    # Safe from any number of concurrent writers/subshells; no shared file offsets.
    local record="$1" tmp
    tmp=$(mktemp "${_OTEL_SPOOL}/.w_XXXXXX") || return 1
    printf '%s\n' "$record" > "$tmp" && mv "$tmp" "${_OTEL_SPOOL}/r_${tmp##*/.w_}"
}

_otel_logs_flush() {
    # Usage: _otel_logs_flush [full]
    # Export queued records in batches of at most _OTEL_MAX_BATCH_SIZE until the
    # spool is empty ("full": stop once fewer than a full batch remains). A mkdir lock keeps the daemon and the exit flush from
    # exporting the same records twice. Files are deleted only AFTER export, so
    # a flush interrupted mid-export is retried rather than lost.
    [ -n "$_OTEL_SPOOL" ] && [ -d "$_OTEL_SPOOL" ] || return 0
    local lock="${_OTEL_TMPDIR}/flush.lock"
    mkdir "$lock" 2>/dev/null || return 0

    local rc=0 files records payload
    while :; do
        files=$(ls "$_OTEL_SPOOL" 2>/dev/null | head -n "$_OTEL_MAX_BATCH_SIZE")
        [ -z "$files" ] && break
        if [ "${1:-}" = "full" ] && \
           [ "$(printf '%s\n' "$files" | wc -l | tr -d ' ')" -lt "$_OTEL_MAX_BATCH_SIZE" ]; then
            break
        fi
        records=$(printf '%s\n' "$files" | (cd "$_OTEL_SPOOL" && xargs cat) \
            | awk 'NF{r=(r==""?$0:r","$0)} END{print r}')
        if [ -n "$records" ]; then
            payload=$(printf '{"resourceLogs":[{"resource":%s,"scopeLogs":[{"scope":%s,"logRecords":[%s]}]}]}' \
                "$(_otel_resource_json)" "$(_otel_scope_json)" "$records")
            _otel_do_export "logs" "$payload" || rc=1
        fi
        printf '%s\n' "$files" | (cd "$_OTEL_SPOOL" && xargs rm -f)
    done
    rmdir "$lock" 2>/dev/null
    return $rc
}

otel_log() {
    # Emit a log record at the specified severity.
    # Usage: otel_log <SEVERITY> <message> [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local severity="$1" message="$2"
    shift 2

    if [ "$_OTEL_BATCH_MODE" = "1" ]; then
        # Batch mode: queue the record; the background batch processor exports
        # when OTEL_BLRP_MAX_EXPORT_BATCH_SIZE records are queued or
        # OTEL_BLRP_SCHEDULE_DELAY has elapsed, whichever comes first.
        local record
        record=$(_otel_log_record_json "$severity" "$message" "$@")
        _otel_spool_enqueue "$record"
    else
        # Sync mode: build single-record payload and export immediately
        local record payload
        record=$(_otel_log_record_json "$severity" "$message" "$@")
        payload=$(printf '{"resourceLogs":[{"resource":%s,"scopeLogs":[{"scope":%s,"logRecords":[%s]}]}]}' \
            "$(_otel_resource_json)" "$(_otel_scope_json)" "$record")
        _otel_do_export "logs" "$payload"
    fi
}

otel_log_trace() { otel_log "TRACE" "$@"; }
otel_log_debug() { otel_log "DEBUG" "$@"; }
otel_log_info()  { otel_log "INFO"  "$@"; }
otel_log_warn()  { otel_log "WARN"  "$@"; }
otel_log_error() { otel_log "ERROR" "$@"; }
otel_log_fatal() { otel_log "FATAL" "$@"; }

# =============================================================================
# SECTION 6: Trace API
# =============================================================================

# SpanKind map
_otel_span_kind_num() {
    case "$(_otel_lowercase "${1:-internal}")" in
        internal)  printf '1' ;;
        server)    printf '2' ;;
        client)    printf '3' ;;
        producer)  printf '4' ;;
        consumer)  printf '5' ;;
        *)         printf '1' ;;
    esac
}

_otel_span_file() { printf '%s/spans/%s' "$_OTEL_TMPDIR" "$1"; }

_otel_span_get() {
    # Read a named field from a span state file.
    local span_id="$1" field="$2"
    grep "^${field}=" "$(_otel_span_file "$span_id")" 2>/dev/null \
        | head -1 | sed "s/^${field}=//"
}

_otel_span_set() {
    # Update (or append) a named field in a span state file.
    local span_id="$1" field="$2" value="$3"
    local file
    file=$(_otel_span_file "$span_id")
    if grep -q "^${field}=" "$file" 2>/dev/null; then
        local tmp="${file}.tmp_$$"
        awk -v k="$field" -v v="$value" -F= \
            'substr($0,1,length(k)+1)==k"=" {print k"="v; next} {print}' \
            "$file" > "$tmp" && mv "$tmp" "$file"
    else
        printf '%s=%s\n' "$field" "$value" >> "$file"
    fi
}

_otel_span_to_otlp_json() {
    # Convert a completed span state file to an OTLP Span JSON object.
    local span_id="$1"
    local file
    file=$(_otel_span_file "$span_id")
    [ -f "$file" ] || return 1

    local trace_id parent_span_id name kind start_ns end_ns
    local status_code status_msg attrs events
    trace_id=$(_otel_span_get "$span_id" "TRACE_ID")
    parent_span_id=$(_otel_span_get "$span_id" "PARENT_SPAN_ID")
    name=$(_otel_span_get "$span_id" "NAME")
    kind=$(_otel_span_get "$span_id" "KIND")
    start_ns=$(_otel_span_get "$span_id" "START_NS")
    end_ns=$(_otel_span_get "$span_id" "END_NS")
    status_code=$(_otel_span_get "$span_id" "STATUS_CODE")
    status_msg=$(_otel_span_get "$span_id" "STATUS_MSG")
    attrs=$(_otel_span_get "$span_id" "ATTRS")
    events=$(_otel_span_get "$span_id" "EVENTS")

    local trace_b64 span_b64 parent_b64
    trace_b64=$(_otel_hex_to_b64 "$trace_id")
    span_b64=$(_otel_hex_to_b64 "$span_id")

    local parent_field=""
    if [ -n "$parent_span_id" ]; then
        parent_b64=$(_otel_hex_to_b64 "$parent_span_id")
        parent_field="\"parentSpanId\":\"${parent_b64}\","
    fi

    local status_json
    if [ "$status_code" = "2" ] && [ -n "$status_msg" ]; then
        status_json=$(printf '{"code":%s,"message":"%s"}' \
            "$status_code" "$(_otel_json_escape "$status_msg")")
    else
        status_json="{\"code\":${status_code}}"
    fi

    printf '{"traceId":"%s","spanId":"%s",%s"name":"%s","kind":%s,"startTimeUnixNano":"%s","endTimeUnixNano":"%s","attributes":[%s],"droppedAttributesCount":0,"events":[%s],"droppedEventsCount":0,"links":[],"droppedLinksCount":0,"status":%s}' \
        "$trace_b64" "$span_b64" "$parent_field" \
        "$(_otel_json_escape "$name")" "$kind" \
        "$start_ns" "$end_ns" \
        "$attrs" "$events" "$status_json"
}

otel_span_start() {
    # Start a new span. Outputs the span_id to stdout.
    # Usage: span_id=$(otel_span_start <name> [kind] [parent_span_id])
    # kind: INTERNAL (default), SERVER, CLIENT, PRODUCER, CONSUMER
    if [ "$_OTEL_SDK_DISABLED" = "1" ]; then
        printf 'noop'
        return 0
    fi
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="${1:-unnamed}" kind="${2:-INTERNAL}" parent_span_id="${3:-}"

    local span_id trace_id
    span_id=$(_otel_gen_span_id)

    # Determine trace ID: inherit from parent span, active context, or generate new
    if [ -n "$parent_span_id" ]; then
        trace_id=$(_otel_span_get "$parent_span_id" "TRACE_ID" 2>/dev/null)
    fi
    if [ -z "$trace_id" ] && [ -n "$_OTEL_TRACE_ID" ]; then
        trace_id="$_OTEL_TRACE_ID"
    fi
    if [ -z "$trace_id" ]; then
        trace_id=$(_otel_gen_trace_id)
    fi

    # Use currently active span as parent if no explicit parent given
    if [ -z "$parent_span_id" ] && [ -n "$_OTEL_SPAN_ID" ]; then
        parent_span_id="$_OTEL_SPAN_ID"
    fi

    local kind_num
    kind_num=$(_otel_span_kind_num "$kind")
    local start_ns
    start_ns=$(_otel_timestamp_ns)

    # Write span state file
    local file
    file=$(_otel_span_file "$span_id")
    {
        printf 'TRACE_ID=%s\n' "$trace_id"
        printf 'PARENT_SPAN_ID=%s\n' "$parent_span_id"
        printf 'NAME=%s\n' "$name"
        printf 'KIND=%s\n' "$kind_num"
        printf 'START_NS=%s\n' "$start_ns"
        printf 'END_NS=\n'
        printf 'STATUS_CODE=0\n'
        printf 'STATUS_MSG=\n'
        printf 'ATTRS=\n'
        printf 'EVENTS=\n'
        printf 'PREV_SPAN=%s\n' "$_OTEL_SPAN_ID"
    } > "$file"

    # Update active context — read _OTEL_SPAN_ID after calling this function
    _OTEL_TRACE_ID="$trace_id"
    _OTEL_SPAN_ID="$span_id"
}

otel_span_end() {
    # End a span, export it, and restore the previous active span context.
    # Usage: otel_span_end <span_id> [OK|ERROR|UNSET] [status_message]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0

    local span_id="$1" span_status="${2:-UNSET}" status_msg="${3:-}"

    [ -z "$span_id" ] && { _otel_warn "otel_span_end: missing span_id"; return 1; }

    local file
    file=$(_otel_span_file "$span_id")
    [ -f "$file" ] || { _otel_warn "otel_span_end: unknown span ${span_id}"; return 1; }

    local end_ns
    end_ns=$(_otel_timestamp_ns)
    _otel_span_set "$span_id" "END_NS" "$end_ns"

    # Map status text to OTel StatusCode number (UNSET=0, OK=1, ERROR=2)
    local status_code
    case "$(_otel_lowercase "$span_status")" in
        ok)    status_code=1 ;;
        error) status_code=2 ;;
        *)     status_code=0 ;;
    esac
    _otel_span_set "$span_id" "STATUS_CODE" "$status_code"
    [ -n "$status_msg" ] && _otel_span_set "$span_id" "STATUS_MSG" "$status_msg"

    # Export span
    local span_json payload trace_id
    span_json=$(_otel_span_to_otlp_json "$span_id")
    trace_id=$(_otel_span_get "$span_id" "TRACE_ID")
    payload=$(printf \
        '{"resourceSpans":[{"resource":%s,"scopeSpans":[{"scope":%s,"spans":[%s]}]}]}' \
        "$(_otel_resource_json)" "$(_otel_scope_json)" "$span_json")
    _otel_do_export "traces" "$payload"

    # Restore previous active context
    local prev_span
    prev_span=$(_otel_span_get "$span_id" "PREV_SPAN")
    if [ "$_OTEL_SPAN_ID" = "$span_id" ]; then
        _OTEL_SPAN_ID="$prev_span"
        # If restoring to a parent span, keep the trace ID
        if [ -z "$prev_span" ]; then
            _OTEL_TRACE_ID=""
        fi
    fi

    # Clean up span file
    rm -f "$file"
}

otel_span_set_attr() {
    # Add or update an attribute on an active span.
    # Usage: otel_span_set_attr <span_id> <key> <value>
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    local span_id="$1" key="$2" value="$3"

    local file
    file=$(_otel_span_file "$span_id")
    [ -f "$file" ] || { _otel_warn "otel_span_set_attr: unknown span ${span_id}"; return 1; }

    local attr_json
    attr_json=$(_otel_attr_json "$key" "$value")
    local current_attrs
    current_attrs=$(_otel_span_get "$span_id" "ATTRS")

    if [ -z "$current_attrs" ]; then
        _otel_span_set "$span_id" "ATTRS" "$attr_json"
    else
        _otel_span_set "$span_id" "ATTRS" "${current_attrs},${attr_json}"
    fi
}

otel_span_add_event() {
    # Add an event to an active span.
    # Usage: otel_span_add_event <span_id> <event_name> [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    local span_id="$1" event_name="$2"
    shift 2

    local file
    file=$(_otel_span_file "$span_id")
    [ -f "$file" ] || { _otel_warn "otel_span_add_event: unknown span ${span_id}"; return 1; }

    local ts attrs_json event_json
    ts=$(_otel_timestamp_ns)
    attrs_json=$(_otel_kv_args_to_attrs_json "$@")
    event_json=$(printf '{"timeUnixNano":"%s","name":"%s","attributes":%s,"droppedAttributesCount":0}' \
        "$ts" "$(_otel_json_escape "$event_name")" "$attrs_json")

    local current_events
    current_events=$(_otel_span_get "$span_id" "EVENTS")
    if [ -z "$current_events" ]; then
        _otel_span_set "$span_id" "EVENTS" "$event_json"
    else
        _otel_span_set "$span_id" "EVENTS" "${current_events},${event_json}"
    fi
}

otel_span_set_status() {
    # Set the status of an active span without ending it.
    # Usage: otel_span_set_status <span_id> <OK|ERROR|UNSET> [message]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    local span_id="$1" span_status="$2" msg="${3:-}"
    local file
    file=$(_otel_span_file "$span_id")
    [ -f "$file" ] || return 1
    local code
    case "$(_otel_lowercase "$span_status")" in
        ok)    code=1 ;;
        error) code=2 ;;
        *)     code=0 ;;
    esac
    _otel_span_set "$span_id" "STATUS_CODE" "$code"
    [ -n "$msg" ] && _otel_span_set "$span_id" "STATUS_MSG" "$msg"
}

# =============================================================================
# SECTION 7: Metrics API
# =============================================================================

_otel_metrics_dir() { printf '%s/metrics' "$_OTEL_TMPDIR"; }

_otel_metric_read_field() {
    # Read a named field from a metric accumulator file.
    grep "^${2}=" "$1" 2>/dev/null | head -1 | sed "s/^${2}=//"
}

_otel_metric_write_field() {
    # Update or append a named field in a metric accumulator file.
    local file="$1" field="$2" value="$3"
    if grep -q "^${field}=" "$file" 2>/dev/null; then
        local tmp="${file}.t_$$"
        awk -v k="$field" -v v="$value" \
            'substr($0,1,length(k)+1)==k"=" {print k"="v; next} {print}' \
            "$file" > "$tmp" && mv "$tmp" "$file"
    else
        printf '%s=%s\n' "$field" "$value" >> "$file"
    fi
}

_otel_counter_file() {
    printf '%s/c_%s' "$(_otel_metrics_dir)" "$(_otel_metric_id "$1" "$2")"
}
_otel_gauge_file() {
    printf '%s/g_%s' "$(_otel_metrics_dir)" "$(_otel_metric_id "$1" "$2")"
}
_otel_histogram_file() {
    printf '%s/h_%s' "$(_otel_metrics_dir)" "$(_otel_metric_id "$1" "$2")"
}

otel_counter_add() {
    # Add a value to a monotonic counter.
    # Usage: otel_counter_add <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    local attrs_json
    attrs_json=$(_otel_kv_args_to_attrs_json "$@")
    local file
    file=$(_otel_counter_file "$name" "$attrs_json")
    local now
    now=$(_otel_timestamp_ns)

    if [ ! -f "$file" ]; then
        {
            printf 'NAME=%s\n' "$name"
            printf 'UNIT=%s\n' "$unit"
            printf 'DESC=\n'
            printf 'START_NS=%s\n' "$now"
            printf 'VALUE=0\n'
            printf 'ATTRS=%s\n' "$attrs_json"
        } > "$file"
    fi

    # Accumulate value using awk for float support
    local current
    current=$(_otel_metric_read_field "$file" "VALUE")
    local new_val
    new_val=$(awk -v a="${current:-0}" -v b="$value" 'BEGIN{printf "%.17g", a+b}')
    _otel_metric_write_field "$file" "VALUE" "$new_val"
}

otel_gauge_set() {
    # Set the current value of a gauge.
    # Usage: otel_gauge_set <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    local attrs_json
    attrs_json=$(_otel_kv_args_to_attrs_json "$@")
    local file
    file=$(_otel_gauge_file "$name" "$attrs_json")
    local now
    now=$(_otel_timestamp_ns)

    if [ ! -f "$file" ]; then
        {
            printf 'NAME=%s\n' "$name"
            printf 'UNIT=%s\n' "$unit"
            printf 'DESC=\n'
            printf 'ATTRS=%s\n' "$attrs_json"
        } > "$file"
    fi

    _otel_metric_write_field "$file" "VALUE" "$value"
    _otel_metric_write_field "$file" "TIME_NS" "$now"
}

otel_histogram_record() {
    # Record a single observation into a histogram.
    # Usage: otel_histogram_record <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    local attrs_json
    attrs_json=$(_otel_kv_args_to_attrs_json "$@")
    local file
    file=$(_otel_histogram_file "$name" "$attrs_json")
    local now
    now=$(_otel_timestamp_ns)

    if [ ! -f "$file" ]; then
        # Initialize: count=0, sum=0, min=+inf sentinel, max=-inf sentinel, all bucket counts=0
        local zero_counts
        zero_counts=$(printf '0 %.0s' $(seq 1 "$_OTEL_HISTO_NBUCKETS") 2>/dev/null || \
            awk 'BEGIN{for(i=0;i<'"$_OTEL_HISTO_NBUCKETS"';i++) printf "0 "; print ""}')
        zero_counts=$(printf '%s' "$zero_counts" | sed 's/ $//')
        {
            printf 'NAME=%s\n' "$name"
            printf 'UNIT=%s\n' "$unit"
            printf 'DESC=\n'
            printf 'START_NS=%s\n' "$now"
            printf 'COUNT=0\n'
            printf 'SUM=0\n'
            printf 'MIN=\n'
            printf 'MAX=\n'
            printf 'BOUNDS=%s\n' "$_OTEL_HISTO_BOUNDS"
            printf 'BUCKET_COUNTS=%s\n' "$zero_counts"
            printf 'ATTRS=%s\n' "$attrs_json"
        } > "$file"
    fi

    # Update accumulator using awk (handles floats)
    local tmp="${file}.t_$$"
    awk -v val="$value" -v now="$now" -v bounds="$_OTEL_HISTO_BOUNDS" '
    BEGIN {
        n = split(bounds, b, " ")
    }
    /^COUNT=/ { gsub(/^COUNT=/, ""); count=$0+1; printf "COUNT=%d\n", count; next }
    /^SUM=/   { gsub(/^SUM=/, ""); printf "SUM=%.17g\n", $0+val; next }
    /^MIN=/   { gsub(/^MIN=/, "")
                # $0 is now the raw string value; check emptiness before numeric conversion
                if ($0 == "" || val+0 < $0+0) printf "MIN=%.17g\n", val+0
                else printf "MIN=%s\n", $0; next }
    /^MAX=/   { gsub(/^MAX=/, "")
                if ($0 == "" || val+0 > $0+0) printf "MAX=%.17g\n", val+0
                else printf "MAX=%s\n", $0; next }
    /^BUCKET_COUNTS=/ {
        gsub(/^BUCKET_COUNTS=/, "")
        nc = split($0, cnt, " ")
        # Find the bucket index for val
        bucket = n  # default: last (+Inf) bucket
        for (i=1; i<=n; i++) {
            if (val <= b[i]+0) { bucket = i-1; break }
        }
        cnt[bucket+1] += 1
        printf "BUCKET_COUNTS="
        for (i=1; i<=nc; i++) { printf "%s%s", (i>1?" ":""), cnt[i] }
        printf "\n"
        next
    }
    /^TIME_NS=/ { printf "TIME_NS=%s\n", now; next }
    { print }
    ' "$file" > "$tmp" && mv "$tmp" "$file"

    # Set TIME_NS if not already set
    if ! grep -q "^TIME_NS=" "$file" 2>/dev/null; then
        printf 'TIME_NS=%s\n' "$now" >> "$file"
    fi
    _otel_metric_write_field "$file" "TIME_NS" "$now"
}

_otel_counter_to_json() {
    # Build OTLP Metric JSON for a counter accumulator file.
    local file="$1"
    local name unit desc start_ns value attrs
    name=$(_otel_metric_read_field "$file" "NAME")
    unit=$(_otel_metric_read_field "$file" "UNIT")
    desc=$(_otel_metric_read_field "$file" "DESC")
    start_ns=$(_otel_metric_read_field "$file" "START_NS")
    value=$(_otel_metric_read_field "$file" "VALUE")
    attrs=$(_otel_metric_read_field "$file" "ATTRS")
    local now
    now=$(_otel_timestamp_ns)

    # Determine if value is integer or float
    local value_field
    if printf '%s' "$value" | grep -qE '^-?[0-9]+$'; then
        value_field="\"asInt\":\"${value}\""
    else
        value_field="\"asDouble\":${value}"
    fi

    printf '{"name":"%s","description":"%s","unit":"%s","sum":{"dataPoints":[{"attributes":%s,"startTimeUnixNano":"%s","timeUnixNano":"%s",%s}],"aggregationTemporality":2,"isMonotonic":true}}' \
        "$(_otel_json_escape "$name")" \
        "$(_otel_json_escape "$desc")" \
        "$(_otel_json_escape "$unit")" \
        "${attrs:-[]}" "$start_ns" "$now" "$value_field"
}

_otel_gauge_to_json() {
    local file="$1"
    local name unit desc value attrs time_ns
    name=$(_otel_metric_read_field "$file" "NAME")
    unit=$(_otel_metric_read_field "$file" "UNIT")
    desc=$(_otel_metric_read_field "$file" "DESC")
    value=$(_otel_metric_read_field "$file" "VALUE")
    attrs=$(_otel_metric_read_field "$file" "ATTRS")
    time_ns=$(_otel_metric_read_field "$file" "TIME_NS")

    local value_field
    if printf '%s' "$value" | grep -qE '^-?[0-9]+$'; then
        value_field="\"asInt\":\"${value}\""
    else
        value_field="\"asDouble\":${value}"
    fi

    printf '{"name":"%s","description":"%s","unit":"%s","gauge":{"dataPoints":[{"attributes":%s,"timeUnixNano":"%s",%s}]}}' \
        "$(_otel_json_escape "$name")" \
        "$(_otel_json_escape "$desc")" \
        "$(_otel_json_escape "$unit")" \
        "${attrs:-[]}" "${time_ns:-0}" "$value_field"
}

_otel_histogram_to_json() {
    local file="$1"
    local name unit desc start_ns count sum minv maxv bounds bucket_counts attrs time_ns
    name=$(_otel_metric_read_field "$file" "NAME")
    unit=$(_otel_metric_read_field "$file" "UNIT")
    desc=$(_otel_metric_read_field "$file" "DESC")
    start_ns=$(_otel_metric_read_field "$file" "START_NS")
    count=$(_otel_metric_read_field "$file" "COUNT")
    sum=$(_otel_metric_read_field "$file" "SUM")
    minv=$(_otel_metric_read_field "$file" "MIN")
    maxv=$(_otel_metric_read_field "$file" "MAX")
    bounds=$(_otel_metric_read_field "$file" "BOUNDS")
    bucket_counts=$(_otel_metric_read_field "$file" "BUCKET_COUNTS")
    attrs=$(_otel_metric_read_field "$file" "ATTRS")
    time_ns=$(_otel_metric_read_field "$file" "TIME_NS")

    # Convert space-separated bounds to JSON array
    local bounds_json bucket_counts_json
    bounds_json=$(printf '%s' "$bounds" | awk '{
        printf "["
        for(i=1;i<=NF;i++){if(i>1)printf ","; printf "%s",$i}
        printf "]"}')
    bucket_counts_json=$(printf '%s' "$bucket_counts" | awk '{
        printf "["
        for(i=1;i<=NF;i++){if(i>1)printf ","; printf "\"%s\"",$i}
        printf "]"}')

    local minmax_fields=""
    [ -n "$minv" ] && minmax_fields="${minmax_fields},\"min\":${minv}"
    [ -n "$maxv" ] && minmax_fields="${minmax_fields},\"max\":${maxv}"

    printf '{"name":"%s","description":"%s","unit":"%s","histogram":{"dataPoints":[{"attributes":%s,"startTimeUnixNano":"%s","timeUnixNano":"%s","count":"%s","sum":%s%s,"explicitBounds":%s,"bucketCounts":%s}],"aggregationTemporality":2}}' \
        "$(_otel_json_escape "$name")" \
        "$(_otel_json_escape "$desc")" \
        "$(_otel_json_escape "$unit")" \
        "${attrs:-[]}" "${start_ns:-0}" "${time_ns:-0}" \
        "${count:-0}" "${sum:-0}" \
        "$minmax_fields" \
        "$bounds_json" "$bucket_counts_json"
}

_otel_metrics_flush() {
    # Export all accumulated metrics and reset counters and histograms.
    # NOTE: find (not a bare glob) so zsh doesn't abort on an unmatched c_*/g_*/h_*.
    local mdir
    mdir=$(_otel_metrics_dir)
    [ -d "$mdir" ] || return 0

    local metrics_json="" first=1 f

    for f in $(find "$mdir" -name 'c_*' 2>/dev/null); do
        [ -f "$f" ] || continue
        local mj
        mj=$(_otel_counter_to_json "$f")
        [ "$first" = "1" ] || metrics_json="${metrics_json},"
        metrics_json="${metrics_json}${mj}"
        first=0
    done

    for f in $(find "$mdir" -name 'g_*' 2>/dev/null); do
        [ -f "$f" ] || continue
        local mj
        mj=$(_otel_gauge_to_json "$f")
        [ "$first" = "1" ] || metrics_json="${metrics_json},"
        metrics_json="${metrics_json}${mj}"
        first=0
    done

    for f in $(find "$mdir" -name 'h_*' 2>/dev/null); do
        [ -f "$f" ] || continue
        local mj
        mj=$(_otel_histogram_to_json "$f")
        [ "$first" = "1" ] || metrics_json="${metrics_json},"
        metrics_json="${metrics_json}${mj}"
        first=0
    done

    [ -z "$metrics_json" ] && return 0

    local payload
    payload=$(printf '{"resourceMetrics":[{"resource":%s,"scopeMetrics":[{"scope":%s,"metrics":[%s]}]}]}' \
        "$(_otel_resource_json)" "$(_otel_scope_json)" "$metrics_json")

    _otel_do_export "metrics" "$payload"
}

# =============================================================================
# SECTION 8: Context Propagation (W3C TraceContext)
# =============================================================================

otel_context_extract() {
    # Parse TRACEPARENT environment variable and populate internal context.
    # Format: 00-{traceId32hex}-{spanId16hex}-{flags2hex}
    # Also checks TRACESTATE for vendor-specific state.
    local tp="${TRACEPARENT:-}"
    [ -z "$tp" ] && return 1

    # Validate basic format
    local version trace_id parent_id flags
    version=$(printf '%s' "$tp" | cut -d'-' -f1)
    trace_id=$(printf '%s' "$tp" | cut -d'-' -f2)
    parent_id=$(printf '%s' "$tp" | cut -d'-' -f3)
    flags=$(printf '%s' "$tp" | cut -d'-' -f4)

    [ ${#trace_id} -ne 32 ] && { _otel_warn "Invalid traceparent: bad trace_id length"; return 1; }
    [ ${#parent_id} -ne 16 ] && { _otel_warn "Invalid traceparent: bad parent_id length"; return 1; }

    # Reject all-zero IDs (invalid per spec)
    case "$trace_id" in
        00000000000000000000000000000000) return 1 ;;
    esac
    case "$parent_id" in
        0000000000000000) return 1 ;;
    esac

    _OTEL_TRACE_ID="$trace_id"
    _OTEL_SPAN_ID="$parent_id"   # parent span becomes active context
    _OTEL_TRACE_FLAGS="$flags"
    return 0
}

otel_context_inject() {
    # Export TRACEPARENT (and optionally TRACESTATE) for child processes.
    # Call before exec/fork to propagate trace context downstream.
    if [ -n "$_OTEL_TRACE_ID" ] && [ -n "$_OTEL_SPAN_ID" ]; then
        export TRACEPARENT="00-${_OTEL_TRACE_ID}-${_OTEL_SPAN_ID}-${_OTEL_TRACE_FLAGS}"
    fi
}

# =============================================================================
# SECTION 9: Flush and Shutdown
# =============================================================================

otel_flush() {
    # Export all pending telemetry: logs, active metrics.
    # Active (unclosed) spans are NOT exported — call otel_span_end first.
    [ "$_OTEL_INITIALIZED" = "0" ] && return 0

    _otel_logs_flush
    _otel_metrics_flush
}

_otel_cleanup() {
    # Remove all temporary files created by this library instance.
    [ -n "$_OTEL_TMPDIR" ] && [ -d "$_OTEL_TMPDIR" ] && rm -rf "$_OTEL_TMPDIR"
    _OTEL_TMPDIR=""
}

_otel_shutdown() {
    # Called by EXIT trap: stop background process, flush, and clean up.
    # Any open spans at this point will emit a warning and be abandoned.
    local exit_code=$?

    # Kill background flush daemon if running
    if [ -n "$_OTEL_BG_PID" ]; then
        kill "$_OTEL_BG_PID" 2>/dev/null
        wait "$_OTEL_BG_PID" 2>/dev/null || true
        _OTEL_BG_PID=""
        # Daemon may have been killed mid-flush; its lock (and unsent files) remain
        rm -rf "${_OTEL_TMPDIR}/flush.lock"
    fi

    # Warn about unclosed spans
    if [ -d "${_OTEL_TMPDIR}/spans" ]; then
        local unclosed
        unclosed=$(ls "${_OTEL_TMPDIR}/spans" 2>/dev/null | wc -l | tr -d ' ')
        [ "${unclosed:-0}" -gt 0 ] && \
            _otel_warn "${unclosed} span(s) were not closed before script exit"
    fi

    # Flush remaining telemetry
    [ "$_OTEL_INITIALIZED" = "1" ] && otel_flush

    _otel_cleanup
    return $exit_code
}

_otel_start_background_flush() {
    # Batch processor. The only process that exports in batch mode (besides the
    # final flush at exit). Wakes every second and exports queued logs when:
    #   - the queue holds >= OTEL_BLRP_MAX_EXPORT_BATCH_SIZE records, or
    #   - OTEL_BLRP_SCHEDULE_DELAY has elapsed since the last export
    # Records beyond OTEL_BLRP_MAX_QUEUE_SIZE are dropped (oldest-listed first).
    # Metrics are flushed on the interval.
    # PID to watch: $$ is the top-level shell even inside a ( subshell ), but zsh
    # can give the real current PID, which matters when otel_init runs in a subshell.
    local parent=$$
    if [ "$_OTEL_SHELL" = "zsh" ]; then
        zmodload zsh/system 2>/dev/null && eval 'parent=${sysparams[pid]}'
    fi
    (
        trap - EXIT SIGTERM SIGINT 2>/dev/null
        elapsed=0
        while :; do
            sleep 1
            if ! kill -0 "$parent" 2>/dev/null; then
                # Parent died without running its exit handler (e.g. SIGKILL):
                # drain what is queued, then stop so we never leak.
                rm -rf "${_OTEL_TMPDIR}/flush.lock"
                _otel_logs_flush 2>/dev/null
                exit 0
            fi
            elapsed=$((elapsed + 1))
            n=$(_otel_spool_count)
            if [ "${n:-0}" -gt "$_OTEL_MAX_QUEUE_SIZE" ]; then
                ls "$_OTEL_SPOOL" | tail -n +$((_OTEL_MAX_QUEUE_SIZE + 1)) \
                    | (cd "$_OTEL_SPOOL" && xargs rm -f)
                _otel_warn "log queue full (max ${_OTEL_MAX_QUEUE_SIZE}); dropped $((n - _OTEL_MAX_QUEUE_SIZE)) record(s)"
                n=$_OTEL_MAX_QUEUE_SIZE
            fi
            if [ "${n:-0}" -ge "$_OTEL_MAX_BATCH_SIZE" ]; then
                _otel_logs_flush full 2>/dev/null     # full batches only
                n=$(_otel_spool_count)
            fi
            if [ "$elapsed" -ge "$_OTEL_BATCH_INTERVAL_S" ]; then
                [ "${n:-0}" -gt 0 ] && _otel_logs_flush 2>/dev/null
                _otel_metrics_flush 2>/dev/null
                elapsed=0
            fi
        done
    ) >/dev/null &
    _OTEL_BG_PID=$!
    _otel_debug "Batch processor started (PID=${_OTEL_BG_PID}, interval=${_OTEL_BATCH_INTERVAL_S}s, max_batch=${_OTEL_MAX_BATCH_SIZE})"
}

# =============================================================================
# SECTION 10: Initialization
# =============================================================================

otel_init() {
    # Initialize the OTel shell SDK from environment variables.
    # Usage: otel_init [service_name] [scope_name] [scope_version]
    # Arguments override OTEL_SERVICE_NAME and related env vars.
    #
    # Reads these environment variables:
    #   OTEL_SDK_DISABLED                   - "true" disables all telemetry
    #   OTEL_SERVICE_NAME                   - service.name resource attribute
    #   OTEL_RESOURCE_ATTRIBUTES            - extra resource attributes (k=v,k=v)
    #   OTEL_LOGS_EXPORTER                  - "otlp" (default), "console", "none"
    #   OTEL_TRACES_EXPORTER                - "otlp" (default), "console", "none"
    #   OTEL_METRICS_EXPORTER               - "otlp" (default), "console", "none"
    #   OTEL_EXPORTER_OTLP_ENDPOINT         - base URL (default: http://localhost:4318)
    #   OTEL_EXPORTER_OTLP_LOGS_ENDPOINT    - override for logs signal
    #   OTEL_EXPORTER_OTLP_TRACES_ENDPOINT  - override for traces signal
    #   OTEL_EXPORTER_OTLP_METRICS_ENDPOINT - override for metrics signal
    #   OTEL_EXPORTER_OTLP_HEADERS          - "key=value,key2=value2"
    #   OTEL_EXPORTER_OTLP_LOGS_HEADERS     - override for logs signal
    #   OTEL_EXPORTER_OTLP_TRACES_HEADERS   - override for traces signal
    #   OTEL_EXPORTER_OTLP_METRICS_HEADERS  - override for metrics signal
    #   OTEL_EXPORTER_OTLP_TIMEOUT          - timeout in ms (default: 10000)
    #   OTEL_EXPORTER_OTLP_COMPRESSION      - "gzip" or "none"
    #   OTEL_EXPORTER_OTLP_CERTIFICATE      - CA certificate file path
    #   OTEL_EXPORTER_OTLP_CLIENT_CERTIFICATE - client cert (mTLS)
    #   OTEL_EXPORTER_OTLP_CLIENT_KEY       - client key (mTLS)
    #   OTEL_LOG_LEVEL                      - SDK log level: debug, info, warn, error
    #   OTEL_ATTRIBUTE_COUNT_LIMIT          - max attributes per record (default: 128)
    #   OTEL_SHELL_BATCH_MODE               - "true": queue logs and export from a background
    #                                         batch processor instead of one POST per record
    #   OTEL_BLRP_SCHEDULE_DELAY            - batch mode: max ms between exports (default: 5000,
    #                                         rounded up to whole seconds)
    #   OTEL_BLRP_MAX_EXPORT_BATCH_SIZE     - batch mode: export as soon as this many records
    #                                         are queued (default: 512)
    #   OTEL_BLRP_MAX_QUEUE_SIZE            - batch mode: records dropped beyond this (default: 2048)
    #   TRACEPARENT                         - W3C trace context from parent process

    [ "$_OTEL_INITIALIZED" = "1" ] && return 0

    # Process positional overrides
    [ -n "${1:-}" ] && export OTEL_SERVICE_NAME="$1"
    [ -n "${2:-}" ] && _OTEL_SCOPE_NAME="$2"
    [ -n "${3:-}" ] && _OTEL_SCOPE_VERSION="$3"

    # SDK disabled check
    _otel_is_true "${OTEL_SDK_DISABLED:-false}" && {
        _OTEL_SDK_DISABLED=1
        _OTEL_INITIALIZED=1
        return 0
    }

    # Service name (OTEL_SERVICE_NAME overrides arg default of "unknown_service")
    _OTEL_SERVICE_NAME="${OTEL_SERVICE_NAME:-unknown_service}"

    # Exporter selection
    _OTEL_LOGS_EXPORTER=$(_otel_lowercase "${OTEL_LOGS_EXPORTER:-otlp}")
    _OTEL_TRACES_EXPORTER=$(_otel_lowercase "${OTEL_TRACES_EXPORTER:-otlp}")
    _OTEL_METRICS_EXPORTER=$(_otel_lowercase "${OTEL_METRICS_EXPORTER:-otlp}")

    # Timeout: env var is in milliseconds; curl needs seconds
    local timeout_ms="${OTEL_EXPORTER_OTLP_TIMEOUT:-10000}"
    _OTEL_TIMEOUT_S=$(awk -v ms="$timeout_ms" 'BEGIN{printf "%d", (ms+999)/1000}')
    [ "$_OTEL_TIMEOUT_S" -lt 1 ] && _OTEL_TIMEOUT_S=1

    # Compression
    local comp
    comp=$(_otel_lowercase "${OTEL_EXPORTER_OTLP_COMPRESSION:-none}")
    [ "$comp" = "gzip" ] && _OTEL_COMPRESSION="gzip" || _OTEL_COMPRESSION=""

    # SDK log level
    case "$(_otel_lowercase "${OTEL_LOG_LEVEL:-info}")" in
        debug) _OTEL_LOG_LEVEL_INT=1 ;;
        info)  _OTEL_LOG_LEVEL_INT=2 ;;
        warn)  _OTEL_LOG_LEVEL_INT=3 ;;
        error) _OTEL_LOG_LEVEL_INT=4 ;;
        *)     _OTEL_LOG_LEVEL_INT=2 ;;
    esac

    # Attribute limits
    _OTEL_ATTR_COUNT_LIMIT="${OTEL_ATTRIBUTE_COUNT_LIMIT:-128}"

    # Batch processor config
    local delay_ms="${OTEL_BLRP_SCHEDULE_DELAY:-5000}"
    _OTEL_BATCH_INTERVAL_S=$(awk -v ms="$delay_ms" 'BEGIN{printf "%d", (ms+999)/1000}')
    [ "$_OTEL_BATCH_INTERVAL_S" -lt 1 ] && _OTEL_BATCH_INTERVAL_S=1
    _OTEL_MAX_BATCH_SIZE="${OTEL_BLRP_MAX_EXPORT_BATCH_SIZE:-512}"
    _OTEL_MAX_QUEUE_SIZE="${OTEL_BLRP_MAX_QUEUE_SIZE:-2048}"

    # Create temp directory (mode 0700 to prevent other users reading telemetry data)
    _OTEL_TMPDIR=$(mktemp -d "${TMPDIR:-/tmp}/otel_$$_XXXXXX")
    chmod 0700 "$_OTEL_TMPDIR"
    mkdir -p "${_OTEL_TMPDIR}/spans" "${_OTEL_TMPDIR}/metrics"
    _OTEL_SPOOL="${_OTEL_TMPDIR}/logq"
    mkdir -p "$_OTEL_SPOOL"

    # Build resource attributes JSON (call after setting _OTEL_SERVICE_NAME)
    _otel_build_resource_attrs

    # Extract parent trace context if TRACEPARENT is set
    otel_context_extract 2>/dev/null || true

    # Register exit handler.
    # zsh: an EXIT trap set inside a function fires when that function returns
    # (i.e. at the end of otel_init), so use the zshexit hook instead.
    if [ "$_OTEL_SHELL" = "zsh" ]; then
        # zshexit runs on exit of the main shell only (not subshells); in a zsh
        # subshell the batch daemon notices the parent is gone and drains the queue.
        zshexit_functions+=(_otel_shutdown)
    else
        # bash: preserve any existing EXIT trap via trap composition
        local existing_trap
        existing_trap=$(trap -p EXIT 2>/dev/null | sed "s/trap -- '//;s/' EXIT//")
        if [ -n "$existing_trap" ]; then
            trap "${existing_trap}; _otel_shutdown" EXIT
        else
            trap '_otel_shutdown' EXIT
        fi
    fi
    # Also handle SIGTERM and SIGINT for graceful shutdown
    trap '_otel_shutdown; trap - SIGTERM; kill -SIGTERM $$' SIGTERM 2>/dev/null || true
    trap '_otel_shutdown; trap - SIGINT;  kill -SIGINT  $$' SIGINT  2>/dev/null || true

    # Optionally start background flush daemon
    # Set OTEL_SHELL_BATCH_MODE=true to enable buffered batching
    if _otel_is_true "${OTEL_SHELL_BATCH_MODE:-false}"; then
        _OTEL_BATCH_MODE=1
        _otel_start_background_flush
    fi

    _OTEL_INITIALIZED=1
    _otel_debug "OTel Shell SDK ${_OTEL_VERSION} initialized (service=${_OTEL_SERVICE_NAME}, logs=${_OTEL_LOGS_EXPORTER}, traces=${_OTEL_TRACES_EXPORTER}, metrics=${_OTEL_METRICS_EXPORTER})"
}
