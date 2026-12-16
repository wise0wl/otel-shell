#!/usr/bin/env bash
# =============================================================================
# otel.sh — OpenTelemetry Shell SDK v0.1.0
#
# Implements the OpenTelemetry API for shell scripts using OTLP/HTTP JSON.
# Compatible with: bash 3.2+, bash 4.x, zsh 5+
# Protocol:       OTLP/HTTP JSON (Content-Type: application/json)
# Dependencies:   curl, awk, sed, mktemp, openssl or /dev/urandom
# No python, perl, xxd or base64 needed: JSON escaping, base64 of trace/span IDs,
# metric IDs and timestamps are all done with shell builtins (no forks).
#
# Usage:
#   . /path/to/otel.sh
#   export OTEL_SERVICE_NAME="my-service"
#   export OTEL_EXPORTER_OTLP_ENDPOINT="http://localhost:4318"
#   otel_init
#   otel_log_info "Hello from shell!" "version=1.0" "env=prod"
#   otel_span_start "my-operation"   # call directly, NOT inside $(...)
#   my_span="$_OTEL_SPAN_ID"
#   otel_span_end "$my_span" "OK"
#   otel_flush  # also called automatically on EXIT
#
# Supported OTEL_ environment variables: see otel_init() below.
# =============================================================================

# ── Load Guard ────────────────────────────────────────────────────────────────
[ "${_OTEL_LOADED:-}" = "1" ] && return 0
_OTEL_LOADED=1

# ── Version and SDK Constants ─────────────────────────────────────────────────
_OTEL_VERSION="0.2.0"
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
_OTEL_TS_MODE=""         # realtime | printf | date  (set by _otel_ts_detect)
_OTEL_TS_LAST_SEC=0
_OTEL_TS_SEQ=0
_OTEL_NOW_NS=""
_OTEL_SEC_BASE=""       # epoch - $SECONDS (bash 3.x clock)
_OTEL_SEC_SYNC=0        # $SECONDS at last sync with `date`
_OTEL_SEC_LAST=0
_OTEL_AMEMO_KEY=$'\002'  # attrs memo (see _otel_attrs_prepare)
_OTEL_AMEMO_JSON=""
_OTEL_AMEMO_H=""
_OTEL_METRIC_INTERVAL_S=60
_OTEL_METRICS_MAX_BATCH=500
_OTEL_GAUGE_KEEP=0
_OTEL_TMPDIR=""
_OTEL_BG_PID=""
_OTEL_AGG_PID=""         # awk metrics aggregator (batch mode only; see _otel_metrics_fifo_start)
_OTEL_METRICS_FIFO=""
_OTEL_METRIC_LINE_MAX=4000  # safety margin under Linux's 4096-byte PIPE_BUF (see otel_gauge_set/otel_counter_add/otel_histogram_record)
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

_otel_ts_detect() {
    # Pick the cheapest clock available. None of these fork except "date".
    #   realtime : $EPOCHREALTIME (zsh via zsh/datetime, bash 5.0+): microseconds
    #   printf   : printf '%(%s)T' builtin (bash 4.2+): whole seconds
    #   seconds  : $SECONDS + a base synced from `date` every 10s (bash 3.x-4.1): whole
    #              seconds, ~one fork per 10s. Re-syncs at once if $SECONDS goes backwards
    #              (script did SECONDS=0); a script that sets SECONDS *forward* skews
    #              timestamps until the next 10s re-sync.
    #   date     : `date +%s` (anything else): whole seconds, one fork per call
    # Whole-second clocks get emulated sub-second precision (see _otel_now_ns).
    if [ "$_OTEL_SHELL" = "zsh" ]; then
        if zmodload zsh/datetime 2>/dev/null && [ -n "${EPOCHREALTIME:-}" ]; then
            _OTEL_TS_MODE="realtime"; return 0
        fi
    elif [ "$_OTEL_SHELL" = "bash" ]; then
        if [ -n "${EPOCHREALTIME:-}" ]; then
            _OTEL_TS_MODE="realtime"; return 0
        fi
        local _t
        if printf -v _t '%(%s)T' -1 2>/dev/null; then
            case "$_t" in ''|*[!0-9]*) ;; *) _OTEL_TS_MODE="printf"; return 0 ;; esac
        fi
        # bash 3.x/4.0/4.1: $SECONDS is whole epoch seconds since shell start, so
        # epoch = base + $SECONDS with `date` consulted only to (re)sync the base.
        if [ -n "${SECONDS+x}" ]; then
            _OTEL_TS_MODE="seconds"; return 0
        fi
    fi
    _OTEL_TS_MODE="date"
}

_otel_seconds_sync() {
    # Read $SECONDS before and after `date`; retry if a second boundary fell in between.
    local a b e
    while :; do
        a="$SECONDS"; e=$(date +%s); b="$SECONDS"
        [ "$a" = "$b" ] && break
    done
    _OTEL_SEC_BASE=$(( e - a ))
    _OTEL_SEC_SYNC="$a"
}

_otel_now_ns() {
    # Sets _OTEL_NOW_NS to nanoseconds since the epoch. Call this directly (not
    # inside $(...)) so it costs no fork and the emulation counter persists.
    local secs frac t
    case "$_OTEL_TS_MODE" in
        realtime)
            t="$EPOCHREALTIME"
            secs="${t%%[.,]*}"                      # decimal separator may be , in some locales
            frac="${t#*[.,]}000000"
            frac="${frac%"${frac#??????}"}"         # first 6 digits (microseconds)
            _OTEL_NOW_NS=$(( secs * 1000000000 + 10#$frac * 1000 ))
            return 0 ;;
        printf) printf -v secs '%(%s)T' -1 ;;
        seconds)
            if [ -z "$_OTEL_SEC_BASE" ] || [ "$SECONDS" -lt "$_OTEL_SEC_LAST" ] \
               || [ $(( SECONDS - _OTEL_SEC_SYNC )) -ge 10 ]; then
                _otel_seconds_sync
            fi
            _OTEL_SEC_LAST="$SECONDS"
            secs=$(( _OTEL_SEC_BASE + SECONDS )) ;;
        *)      secs=$(date +%s) ;;
    esac
    # Emulated precision: records in the same second get strictly increasing
    # offsets of 1 microsecond so their order is preserved.
    if [ "$secs" = "$_OTEL_TS_LAST_SEC" ]; then
        [ "$_OTEL_TS_SEQ" -lt 999999 ] && _OTEL_TS_SEQ=$(( _OTEL_TS_SEQ + 1 ))
    else
        _OTEL_TS_LAST_SEC="$secs"
        _OTEL_TS_SEQ=0
    fi
    _OTEL_NOW_NS=$(( secs * 1000000000 + _OTEL_TS_SEQ * 1000 ))
}

_otel_ts_detect

_otel_timestamp_ns() {
    # Printing form (forks when captured with $(...); prefer _otel_now_ns).
    _otel_now_ns
    printf '%s' "$_OTEL_NOW_NS"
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

_otel_hex_to_b64_v() {
    # Pure-shell hex -> base64 (OTLP JSON wants base64 for bytes fields).
    # Sets _OTEL_B64. Zero forks.
    local hex="$1" len i=0 v out="" A='ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    case "$hex" in *[!0-9a-fA-F]*|'') _OTEL_B64="$hex"; return 0 ;; esac
    len=${#hex}
    [ $(( len % 2 )) -ne 0 ] && { _OTEL_B64="$hex"; return 0; }
    while [ $(( i + 6 )) -le "$len" ]; do
        v=$(( 16#${hex:$i:6} ))
        out="${out}${A:$(( (v >> 18) & 63 )):1}${A:$(( (v >> 12) & 63 )):1}${A:$(( (v >> 6) & 63 )):1}${A:$(( v & 63 )):1}"
        i=$(( i + 6 ))
    done
    case $(( len - i )) in
        2) v=$(( 16#${hex:$i:2} << 16 ))
           out="${out}${A:$(( (v >> 18) & 63 )):1}${A:$(( (v >> 12) & 63 )):1}==" ;;
        4) v=$(( 16#${hex:$i:4} << 8 ))
           out="${out}${A:$(( (v >> 18) & 63 )):1}${A:$(( (v >> 12) & 63 )):1}${A:$(( (v >> 6) & 63 )):1}=" ;;
    esac
    _OTEL_B64="$out"
}

_otel_hex_to_b64() {
    _otel_hex_to_b64_v "$1"
    printf '%s' "$_OTEL_B64"
}

_otel_hash_v() {
    # 20-hex-digit hash of a string, sets _OTEL_HASH: two independent 32-bit
    # hashes (djb2 + sdbm) plus the length. Pure shell, no forks.
    local s="$1" i=0 n h1=5381 h2=0 c code
    n=${#s}
    while [ "$i" -lt "$n" ]; do
        c="${s:$i:1}"
        printf -v code '%d' "'$c"
        h1=$(( (h1 * 33 + code) & 4294967295 ))
        h2=$(( (code + (h2 << 6) + (h2 << 16) - h2) & 4294967295 ))
        i=$(( i + 1 ))
    done
    printf -v _OTEL_HASH '%08x%08x%04x' "$h1" "$h2" "$(( n & 65535 ))"
}

_otel_metric_id_v() {
    # Stable ID for a (name, attrs_json) pair, sets _OTEL_MID.
    _otel_hash_v "${1}${2}"
    _OTEL_MID="$_OTEL_HASH"
}

_otel_attrs_prepare() {
    # key=value args -> _OTEL_ATTRS (JSON) and _OTEL_ATTRS_H (hash of that JSON).
    # Memoizes the last argument list: a loop emitting many fields for the same
    # connection/labels pays for the attribute JSON and its hash once.
    local key="" a
    for a in "$@"; do key="${key}${a}"$'\001'; done
    if [ "$key" != "$_OTEL_AMEMO_KEY" ]; then
        _otel_kv_args_to_attrs_v "$@"
        _otel_hash_v "$_OTEL_ATTRS"
        _OTEL_AMEMO_KEY="$key"; _OTEL_AMEMO_JSON="$_OTEL_ATTRS"; _OTEL_AMEMO_H="$_OTEL_HASH"
    fi
    _OTEL_ATTRS="$_OTEL_AMEMO_JSON"
    _OTEL_ATTRS_H="$_OTEL_AMEMO_H"
}

_otel_metric_id() {
    _otel_metric_id_v "$1" "$2"
    printf '%s' "$_OTEL_MID"
}

# =============================================================================
# SECTION 2: JSON Utilities
# =============================================================================

_otel_json_escape_v() {
    # Escape a string for inclusion in a JSON string (no surrounding quotes).
    # Sets _OTEL_ESC. Pure shell, no forks.
    # Fast path: nothing to escape (the overwhelmingly common case).
    case "$1" in
        *\"*|*\\*|*[[:cntrl:]]*) ;;
        *) _OTEL_ESC="$1"; return 0 ;;
    esac
    # Slow path: copy the clean prefix, then handle one special char at a time.
    # Only concatenation is used (not ${var//pat/rep}): its replacement-string
    # escaping differs between bash 3.2, bash 5.2+ and zsh.
    local rest="$1" out="" bs='\' dq='"' p1 p2 p3 pre c code h4
    while [ -n "$rest" ]; do
        p1="${rest%%\"*}"; p2="${rest%%\\*}"; p3="${rest%%[[:cntrl:]]*}"
        pre="$p1"
        [ "${#p2}" -lt "${#pre}" ] && pre="$p2"
        [ "${#p3}" -lt "${#pre}" ] && pre="$p3"
        if [ "${#pre}" -eq "${#rest}" ]; then out="${out}${rest}"; break; fi
        out="${out}${pre}"
        rest="${rest:${#pre}}"
        c="${rest:0:1}"
        rest="${rest:1}"
        case "$c" in
            "$dq")      out="${out}${bs}${dq}" ;;
            "$bs")      out="${out}${bs}${bs}" ;;
            $'\n')      out="${out}${bs}n" ;;
            $'\t')      out="${out}${bs}t" ;;
            $'\r')      out="${out}${bs}r" ;;
            $'\b')      out="${out}${bs}b" ;;
            $'\f')      out="${out}${bs}f" ;;
            *)          printf -v code '%d' "'$c"
                        if [ "$code" -lt 32 ]; then
                            printf -v h4 '%04x' "$code"
                            out="${out}${bs}u${h4}"
                        else
                            out="${out}${c}"          # e.g. DEL: legal unescaped in JSON
                        fi ;;
        esac
    done
    _OTEL_ESC="$out"
}

_otel_json_escape() {
    _otel_json_escape_v "$1"
    printf '%s' "$_OTEL_ESC"
}

_otel_is_int() {
    local v="${1#-}"
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

_otel_is_plain_int() {
    # Integer that is safe in shell arithmetic: no leading zeros (octal), <= 18 digits.
    local v="${1#-}"
    case "$v" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
    [ "${#v}" -le 18 ]
}

_otel_is_float() {
    # ^-?[0-9]*\.[0-9]+([eE][+-]?[0-9]+)?$   without forking grep
    local v="${1#-}" m e ip fp
    case "$v" in
        *[eE]*) m="${v%%[eE]*}"; e="${v#*[eE]}"; e="${e#[+-]}"
                case "$e" in ''|*[!0-9]*) return 1 ;; esac ;;
        *)      m="$v" ;;
    esac
    case "$m" in *.*) ;; *) return 1 ;; esac
    ip="${m%%.*}"; fp="${m#*.}"
    case "$ip" in *[!0-9]*) return 1 ;; esac
    case "$fp" in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

_otel_value_type_json_v() {
    # Convert a value string to an OTLP AnyValue JSON object (sets _OTEL_VAL).
    # Auto-detects type: bool -> boolValue, integer -> intValue,
    # float -> doubleValue, everything else -> stringValue
    local v="$1"
    case "$v" in
        true|false) _OTEL_VAL="{\"boolValue\":${v}}" ;;
        "")         _OTEL_VAL='{"stringValue":""}' ;;
        *)
            if _otel_is_int "$v"; then
                # 64-bit integers must be quoted in OTLP JSON
                _OTEL_VAL="{\"intValue\":\"${v}\"}"
            elif _otel_is_float "$v"; then
                _OTEL_VAL="{\"doubleValue\":${v}}"
            else
                _otel_json_escape_v "$v"
                _OTEL_VAL="{\"stringValue\":\"${_OTEL_ESC}\"}"
            fi ;;
    esac
}

_otel_value_type_json() {
    _otel_value_type_json_v "$1"
    printf '%s' "$_OTEL_VAL"
}

_otel_attr_json_v() {
    # Build a single OTLP attribute {"key":"...","value":{...}} (sets _OTEL_ATTR)
    _otel_json_escape_v "$1"
    local k="$_OTEL_ESC"
    _otel_value_type_json_v "$2"
    _OTEL_ATTR="{\"key\":\"${k}\",\"value\":${_OTEL_VAL}}"
}

_otel_attr_json() {
    _otel_attr_json_v "$1" "$2"
    printf '%s' "$_OTEL_ATTR"
}

_otel_kv_args_to_attrs_v() {
    # Convert "key=value" arguments to a JSON array of OTLP attributes (sets
    # _OTEL_ATTRS). Values are type-detected. At most _OTEL_ATTR_COUNT_LIMIT.
    local result="[" first=1 count=0 arg key value
    for arg in "$@"; do
        [ "$count" -ge "$_OTEL_ATTR_COUNT_LIMIT" ] && break
        key="${arg%%=*}"
        value="${arg#*=}"
        [ -z "$key" ] && continue
        [ "$first" = "1" ] || result="${result},"
        _otel_attr_json_v "$key" "$value"
        result="${result}${_OTEL_ATTR}"
        first=0
        count=$(( count + 1 ))
    done
    _OTEL_ATTRS="${result}]"
}

_otel_kv_args_to_attrs_json() {
    _otel_kv_args_to_attrs_v "$@"
    printf '%s' "$_OTEL_ATTRS"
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

_otel_severity_number_v() {
    # Map severity text to OTel SeverityNumber (sets _OTEL_SEVNUM). No forks.
    # Accepts trace/debug/info/warn/error/fatal in any case, with optional 1-4
    # suffix, plus "warning". Unknown text maps to 0 (UNSPECIFIED).
    local s="$1" base d=1 off=0 hasd=0
    case "$s" in
        *[1-4]) d="${s#"${s%?}"}"; base="${s%?}"; hasd=1 ;;
        *)      base="$s" ;;
    esac
    case "$base" in
        [Tt][Rr][Aa][Cc][Ee])                  off=1 ;;
        [Dd][Ee][Bb][Uu][Gg])                  off=5 ;;
        [Ii][Nn][Ff][Oo])                      off=9 ;;
        [Ww][Aa][Rr][Nn])                      off=13 ;;
        [Ww][Aa][Rr][Nn][Ii][Nn][Gg])          [ "$hasd" = 0 ] && off=13 ;;
        [Ee][Rr][Rr][Oo][Rr])                  off=17 ;;
        [Ff][Aa][Tt][Aa][Ll])                  off=21 ;;
    esac
    if [ "$off" = 0 ]; then _OTEL_SEVNUM=0; else _OTEL_SEVNUM=$(( off + d - 1 )); fi
}

_otel_severity_number() {
    _otel_severity_number_v "$1"
    printf '%s' "$_OTEL_SEVNUM"
}

_otel_log_record_v() {
    # Build a single OTLP log record JSON object into _OTEL_REC (no forks).
    # Args: severity_text message [key=value ...]
    local severity_text="$1" message="$2"
    shift 2

    _otel_now_ns
    local ts="$_OTEL_NOW_NS" sevnum sevtxt body attrs
    _otel_severity_number_v "$severity_text"; sevnum="$_OTEL_SEVNUM"
    _otel_json_escape_v "$severity_text";     sevtxt="$_OTEL_ESC"
    _otel_json_escape_v "$message";           body="$_OTEL_ESC"
    _otel_kv_args_to_attrs_v "$@";            attrs="$_OTEL_ATTRS"

    printf -v _OTEL_REC \
        '{"timeUnixNano":"%s","observedTimeUnixNano":"%s","severityNumber":%s,"severityText":"%s","body":{"stringValue":"%s"},"attributes":%s,"droppedAttributesCount":0' \
        "$ts" "$ts" "$sevnum" "$sevtxt" "$body" "$attrs"

    # Inject trace/span context if an active span exists
    if [ -n "$_OTEL_TRACE_ID" ] && [ -n "$_OTEL_SPAN_ID" ]; then
        local trace_b64 span_b64
        _otel_hex_to_b64_v "$_OTEL_TRACE_ID"; trace_b64="$_OTEL_B64"
        _otel_hex_to_b64_v "$_OTEL_SPAN_ID";  span_b64="$_OTEL_B64"
        _OTEL_REC="${_OTEL_REC},\"traceId\":\"${trace_b64}\",\"spanId\":\"${span_b64}\",\"flags\":$(( 16#${_OTEL_TRACE_FLAGS} ))"
    fi
    _OTEL_REC="${_OTEL_REC}}"
}

_otel_log_record_json() {
    _otel_log_record_v "$@"
    printf '%s' "$_OTEL_REC"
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
        _otel_log_record_v "$severity" "$message" "$@"
        _otel_spool_enqueue "$_OTEL_REC"
    else
        # Sync mode: build single-record payload and export immediately
        local payload sn sv
        _otel_log_record_v "$severity" "$message" "$@"
        _otel_json_escape_v "$_OTEL_SCOPE_NAME";    sn="$_OTEL_ESC"
        _otel_json_escape_v "$_OTEL_SCOPE_VERSION"; sv="$_OTEL_ESC"
        printf -v payload '{"resourceLogs":[{"resource":{"attributes":%s,"droppedAttributesCount":0},"scopeLogs":[{"scope":{"name":"%s","version":"%s"},"logRecords":[%s]}]}]}' \
            "$_OTEL_RESOURCE_ATTRS_JSON" "$sn" "$sv" "$_OTEL_REC"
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
    _otel_now_ns; start_ns="$_OTEL_NOW_NS"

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
    _otel_now_ns; end_ns="$_OTEL_NOW_NS"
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
    _otel_now_ns; ts="$_OTEL_NOW_NS"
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
    # Read a named field from a metric accumulator file (builtins only).
    local line
    [ -f "$1" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            "${2}="*) printf '%s\n' "${line#"${2}="}"; return 0 ;;
        esac
    done < "$1"
}

_otel_metric_write_field() {
    # Update or append a named field in a metric accumulator file (builtins only).
    local file="$1" field="$2" value="$3" line out="" found=0 nl=$'\n'
    if [ -f "$file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                "${field}="*) out="${out}${field}=${value}${nl}"; found=1 ;;
                *)            out="${out}${line}${nl}" ;;
            esac
        done < "$file"
    fi
    [ "$found" = 1 ] || out="${out}${field}=${value}${nl}"
    printf '%s' "$out" > "$file"
}

# Sets _OTEL_MFILE to the accumulator path for (kind c|g|h, name, attrs_json). No forks.
_otel_metric_file_v() {
    # $4 (optional): precomputed hash of $3, from _otel_attrs_prepare
    local ah="${4:-}"
    _otel_hash_v "$2"
    if [ -z "$ah" ]; then
        local nh="$_OTEL_HASH"
        _otel_hash_v "$3"; ah="$_OTEL_HASH"
        _OTEL_MFILE="${_OTEL_TMPDIR}/metrics/${1}_${nh}${ah}"
    else
        _OTEL_MFILE="${_OTEL_TMPDIR}/metrics/${1}_${_OTEL_HASH}${ah}"
    fi
}
_otel_counter_file()   { _otel_metric_file_v c "$1" "$2"; printf '%s' "$_OTEL_MFILE"; }
_otel_gauge_file()     { _otel_metric_file_v g "$1" "$2"; printf '%s' "$_OTEL_MFILE"; }
_otel_histogram_file() { _otel_metric_file_v h "$1" "$2"; printf '%s' "$_OTEL_MFILE"; }

otel_counter_add() {
    # Add a value to a monotonic counter.
    # Usage: otel_counter_add <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    if [ -n "$_OTEL_METRICS_FIFO" ]; then
        _otel_metrics_fifo_send c "$name" "$value" "$unit" "$@" || return 1
        return 0
    fi

    _otel_attrs_prepare "$@"
    local attrs_json="$_OTEL_ATTRS"
    _otel_metric_file_v c "$name" "$attrs_json" "$_OTEL_ATTRS_H"
    local file="$_OTEL_MFILE"

    if [ ! -f "$file" ]; then
        _otel_now_ns
        printf 'NAME=%s\nUNIT=%s\nDESC=\nSTART_NS=%s\nVALUE=0\nATTRS=%s\n' \
            "$name" "$unit" "$_OTEL_NOW_NS" "$attrs_json" > "$file"
    fi

    local current new_val
    current=$(_otel_metric_read_field "$file" "VALUE")
    current="${current:-0}"
    if _otel_is_plain_int "$current" && _otel_is_plain_int "$value"; then
        new_val=$(( current + value ))            # integers: no fork
    else
        # floats: awk
        new_val=$(awk -v a="$current" -v b="$value" 'BEGIN{printf "%.17g", a+b}')
    fi
    _otel_metric_write_field "$file" "VALUE" "$new_val"
}

otel_gauge_set() {
    # Set the current value of a gauge.
    # Usage: otel_gauge_set <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    if [ -n "$_OTEL_METRICS_FIFO" ]; then
        # Batch mode: hand the raw fields to the aggregator over the fifo
        # instead of escaping/hashing/file-writing here. Every attribute's
        # JSON-escaping and the per-(name,attrs) accumulation happen on the
        # aggregator side; this call is just string-building a line plus one
        # write(2) to an already-open fd.
        _otel_metrics_fifo_send g "$name" "$value" "$unit" "$@" || return 1
        return 0
    fi

    _otel_attrs_prepare "$@"
    _otel_metric_file_v g "$name" "$_OTEL_ATTRS" "$_OTEL_ATTRS_H"
    _otel_now_ns

    # One write of the whole (small, fixed-schema) state file; no read-modify-write.
    printf 'NAME=%s\nUNIT=%s\nDESC=\nATTRS=%s\nVALUE=%s\nTIME_NS=%s\n' \
        "$name" "$unit" "$_OTEL_ATTRS" "$value" "$_OTEL_NOW_NS" > "$_OTEL_MFILE"
}

otel_gauge_set_many() {
    # Record many gauge data points in one call. Reads stdin, one point per line,
    # TAB-separated:   name <TAB> value <TAB> unit <TAB> key=value <TAB> key=value ...
    # Blank lines and lines starting with # are skipped. All points share one
    # timestamp (one clock read), and consecutive points with the same attributes
    # reuse the attribute JSON and hash. In batch mode (OTEL_SHELL_BATCH_MODE=
    # true) each line is instead handed to the fifo aggregator (see
    # otel_gauge_set); the shared timestamp there is the next flush's, not
    # this call's.
    #   printf '%s\t%s\t%s\t%s\n' tcp.rtt 12 ms "peer=10.0.0.1:80" tcp.cwnd 10 1 "peer=10.0.0.1:80" \
    #     | otel_gauge_set_many
    # Prints nothing; returns 0. Malformed lines are skipped with a warning.
    [ "$_OTEL_SDK_DISABLED" = "1" ] && { cat >/dev/null; return 0; }
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local line rest f name value unit tab=$'\t'
    _otel_now_ns
    local now="$_OTEL_NOW_NS"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; esac
        set --
        rest="$line"
        while :; do
            case "$rest" in
                *"$tab"*) f="${rest%%"$tab"*}"; rest="${rest#*"$tab"}"; set -- "$@" "$f" ;;
                *)        set -- "$@" "$rest"; break ;;
            esac
        done
        if [ "$#" -lt 2 ] || [ -z "$1" ]; then
            _otel_warn "otel_gauge_set_many: skipping malformed line: ${line}"
            continue
        fi
        name="$1"; value="$2"; unit="${3:-1}"
        if [ "$#" -ge 3 ]; then shift 3; else shift "$#"; fi
        if [ -n "$_OTEL_METRICS_FIFO" ]; then
            _otel_metrics_fifo_send g "$name" "$value" "$unit" "$@"
            continue
        fi
        _otel_attrs_prepare "$@"
        _otel_metric_file_v g "$name" "$_OTEL_ATTRS" "$_OTEL_ATTRS_H"
        printf 'NAME=%s\nUNIT=%s\nDESC=\nATTRS=%s\nVALUE=%s\nTIME_NS=%s\n' \
            "$name" "$unit" "$_OTEL_ATTRS" "$value" "$now" > "$_OTEL_MFILE"
    done
}

otel_histogram_record() {
    # Record a single observation into a histogram.
    # Usage: otel_histogram_record <name> <value> [unit] [key=value ...]
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init

    local name="$1" value="$2" unit="${3:-1}"
    shift 3 2>/dev/null || shift $#

    if [ -n "$_OTEL_METRICS_FIFO" ]; then
        _otel_metrics_fifo_send h "$name" "$value" "$unit" "$@" || return 1
        return 0
    fi

    _otel_attrs_prepare "$@"
    local attrs_json="$_OTEL_ATTRS"
    _otel_metric_file_v h "$name" "$attrs_json" "$_OTEL_ATTRS_H"
    local file="$_OTEL_MFILE"
    local now
    _otel_now_ns; now="$_OTEL_NOW_NS"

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

_otel_metric_load() {
    # Read a whole metric state file in ONE pass (no subshells) into _M_* variables.
    local line
    _M_NAME="" _M_UNIT="" _M_DESC="" _M_START_NS="" _M_VALUE="" _M_ATTRS="" _M_TIME_NS=""
    _M_COUNT="" _M_SUM="" _M_MIN="" _M_MAX="" _M_BOUNDS="" _M_BUCKETS=""
    [ -f "$1" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            NAME=*)          _M_NAME="${line#NAME=}" ;;
            UNIT=*)          _M_UNIT="${line#UNIT=}" ;;
            DESC=*)          _M_DESC="${line#DESC=}" ;;
            START_NS=*)      _M_START_NS="${line#START_NS=}" ;;
            VALUE=*)         _M_VALUE="${line#VALUE=}" ;;
            ATTRS=*)         _M_ATTRS="${line#ATTRS=}" ;;
            TIME_NS=*)       _M_TIME_NS="${line#TIME_NS=}" ;;
            COUNT=*)         _M_COUNT="${line#COUNT=}" ;;
            SUM=*)           _M_SUM="${line#SUM=}" ;;
            MIN=*)           _M_MIN="${line#MIN=}" ;;
            MAX=*)           _M_MAX="${line#MAX=}" ;;
            BOUNDS=*)        _M_BOUNDS="${line#BOUNDS=}" ;;
            BUCKET_COUNTS=*) _M_BUCKETS="${line#BUCKET_COUNTS=}" ;;
        esac
    done < "$1"
}

_otel_is_json_number() {
    # JSON-valid number for asInt/asDouble: int, decimal, or exponent form.
    local v="${1#-}" m
    _otel_is_int "$1" && return 0
    _otel_is_float "$1" && return 0
    case "$v" in
        *[eE]*) m="${v%%[eE]*}"
                case "$m" in ''|*[!0-9]*) return 1 ;; esac
                local e="${v#*[eE]}"; e="${e#[+-]}"
                case "$e" in ''|*[!0-9]*) return 1 ;; esac
                return 0 ;;
    esac
    return 1
}

_otel_metric_head_v() {
    # Escaped name/description/unit of the loaded metric -> _MH_NAME/_MH_DESC/_MH_UNIT
    _otel_json_escape_v "$_M_NAME"; _MH_NAME="$_OTEL_ESC"
    _otel_json_escape_v "$_M_DESC"; _MH_DESC="$_OTEL_ESC"
    _otel_json_escape_v "$_M_UNIT"; _MH_UNIT="$_OTEL_ESC"
}

_otel_number_field_v() {
    # "asInt":"5" or "asDouble":1.5 for a numeric string; returns 1 if not a number.
    if _otel_is_int "$1"; then _OTEL_NF="\"asInt\":\"${1}\""
    elif _otel_is_json_number "$1"; then _OTEL_NF="\"asDouble\":${1}"
    else return 1; fi
}

_otel_counter_json_v() {
    # Needs _otel_metric_load first. Sets _OTEL_MJ.
    _otel_number_field_v "$_M_VALUE" || return 1
    _otel_now_ns
    _otel_metric_head_v
    printf -v _OTEL_MJ '{"name":"%s","description":"%s","unit":"%s","sum":{"dataPoints":[{"attributes":%s,"startTimeUnixNano":"%s","timeUnixNano":"%s",%s}],"aggregationTemporality":2,"isMonotonic":true}}' \
        "$_MH_NAME" "$_MH_DESC" "$_MH_UNIT" "${_M_ATTRS:-[]}" "$_M_START_NS" "$_OTEL_NOW_NS" "$_OTEL_NF"
}

_otel_gauge_json_v() {
    # Needs _otel_metric_load first. Fails (returns 1) for a file caught mid-write
    # or holding a non-numeric value; the caller skips it.
    [ -n "$_M_VALUE" ] || return 1
    _otel_number_field_v "$_M_VALUE" || return 1
    _otel_metric_head_v
    printf -v _OTEL_MJ '{"name":"%s","description":"%s","unit":"%s","gauge":{"dataPoints":[{"attributes":%s,"timeUnixNano":"%s",%s}]}}' \
        "$_MH_NAME" "$_MH_DESC" "$_MH_UNIT" "${_M_ATTRS:-[]}" "${_M_TIME_NS:-0}" "$_OTEL_NF"
}

_otel_words_json_v() {
    # "a b c" -> [a,b,c]  (or ["a","b","c"] when $2 = quote). Pure shell.
    local rest="$1" q="${2:-}" out="" w
    while [ -n "$rest" ]; do
        case "$rest" in
            *' '*) w="${rest%% *}"; rest="${rest#* }" ;;
            *)     w="$rest"; rest="" ;;
        esac
        [ -z "$w" ] && continue
        [ -n "$out" ] && out="${out},"
        if [ -n "$q" ]; then out="${out}\"${w}\""; else out="${out}${w}"; fi
    done
    _OTEL_WJ="[${out}]"
}

_otel_histogram_json_v() {
    # Needs _otel_metric_load first. Sets _OTEL_MJ.
    _otel_metric_head_v
    local bounds_json bucket_json minmax=""
    _otel_words_json_v "$_M_BOUNDS";        bounds_json="$_OTEL_WJ"
    _otel_words_json_v "$_M_BUCKETS" quote; bucket_json="$_OTEL_WJ"
    [ -n "$_M_MIN" ] && minmax="${minmax},\"min\":${_M_MIN}"
    [ -n "$_M_MAX" ] && minmax="${minmax},\"max\":${_M_MAX}"
    printf -v _OTEL_MJ '{"name":"%s","description":"%s","unit":"%s","histogram":{"dataPoints":[{"attributes":%s,"startTimeUnixNano":"%s","timeUnixNano":"%s","count":"%s","sum":%s%s,"explicitBounds":%s,"bucketCounts":%s}],"aggregationTemporality":2}}' \
        "$_MH_NAME" "$_MH_DESC" "$_MH_UNIT" "${_M_ATTRS:-[]}" "${_M_START_NS:-0}" "${_M_TIME_NS:-0}" \
        "${_M_COUNT:-0}" "${_M_SUM:-0}" "$minmax" "$bounds_json" "$bucket_json"
}

# Printing wrappers (one subshell each; the flush path uses the _v forms above).
_otel_counter_to_json()   { _otel_metric_load "$1" && _otel_counter_json_v   && printf '%s' "$_OTEL_MJ"; }
_otel_gauge_to_json()     { _otel_metric_load "$1" && _otel_gauge_json_v     && printf '%s' "$_OTEL_MJ"; }
_otel_histogram_to_json() { _otel_metric_load "$1" && _otel_histogram_json_v && printf '%s' "$_OTEL_MJ"; }

_otel_metrics_export_chunk() {
    # Export a comma-joined list of metric JSON objects as one OTLP request.
    local payload sn sv
    _otel_json_escape_v "$_OTEL_SCOPE_NAME";    sn="$_OTEL_ESC"
    _otel_json_escape_v "$_OTEL_SCOPE_VERSION"; sv="$_OTEL_ESC"
    printf -v payload '{"resourceMetrics":[{"resource":{"attributes":%s,"droppedAttributesCount":0},"scopeMetrics":[{"scope":{"name":"%s","version":"%s"},"metrics":[%s]}]}]}' \
        "$_OTEL_RESOURCE_ATTRS_JSON" "$sn" "$sv" "$1"
    _otel_do_export "metrics" "$payload"
}

otel_metrics_export_raw() {
    # Export pre-built OTLP Metric JSON object(s) in one request, wrapped in
    # the configured resource/scope, using the configured exporter/retry.
    # For a producer that assembles its own batch elsewhere (e.g. one Gauge
    # per field, with every data point for a sampling tick folded into that
    # field's "dataPoints" array by some other tool, such as an awk program
    # that already parses the source data once) instead of accumulating one
    # data point at a time through otel_gauge_set/otel_counter_add/
    # otel_histogram_record. Keeps at most _OTEL_METRICS_MAX_BATCH top-level
    # metric objects per call; split a larger batch across multiple calls.
    # Usage: otel_metrics_export_raw '{"name":"...","gauge":{"dataPoints":[...]}},{...}'
    [ "$_OTEL_SDK_DISABLED" = "1" ] && return 0
    [ "$_OTEL_INITIALIZED" = "0" ] && otel_init
    [ -z "$1" ] && return 0
    _otel_metrics_export_chunk "$1"
}

# =============================================================================
# SECTION 7b: Metrics aggregator (batch mode only)
# =============================================================================
# otel_gauge_set/otel_counter_add/otel_histogram_record's default path (see
# below) does one file open+write+close per call, which is fine for
# occasional calls but costs ~1ms/call even with every other per-call cost
# (JSON escaping, hashing, timestamping) reduced to zero forks -- that floor
# is the number of filesystem operations, not CPU work, and no amount of
# escaping/hashing optimization changes it. A producer calling these hundreds
# or thousands of times per second (e.g. once per socket per numeric field,
# every second) needs a different mechanism: every call becomes one write(2)
# to an already-open pipe (cheap, amortizes the one open() across the whole
# process lifetime), and a single long-running awk process on the other end
# accumulates per-(name,attrs) state in its own associative arrays --
# gauges as last-value-wins, counters and histograms as running totals -- and
# serializes/exports it on a timer -- no per-point file at all. Opt in with
# OTEL_SHELL_BATCH_MODE=true; each function falls back to the original
# per-file mechanism when batch mode is off, so a script making a handful of
# metric calls over its whole lifetime (the common case) pays no new setup
# cost.
#
# Benchmarked (otel-shell README's own microbenchmark harness, 150 sockets x
# 39 fields = 5,850 gauge updates in one tick): ~0.13s of writer-side cost to
# push all 5,850 points through the fifo (vs. ~6.3s calling otel_gauge_set
# that many times against the per-file mechanism), ~0.33s end to end
# including the aggregator serializing and this process reading the result
# back out.
#
# Gauges, counters and histograms share one fifo and one aggregator process,
# distinguished by a leading kind field ("g"/"c"/"h") on each line -- see
# _otel_metrics_fifo_send. Gauges are last-value-wins and evicted if not
# touched since the last flush (a closed socket's old value should stop
# being reported, not linger); counters and histograms are cumulative and
# are never evicted, matching the semantics of the file-based
# _otel_metrics_flush path below. A counter/histogram series' startTimeUnixNano
# is the timestamp of the flush in which it was first seen (not the moment of
# its first call) -- consistent with the existing one-timestamp-per-flush
# design (every point in a tick comes from one snapshot at effectively the
# same instant), at the cost of a few milliseconds of imprecision on the very
# first flush a series appears in.

_otel_metrics_fifo_send() {
    # Builds one aggregator line and writes it as a single write(2) call to
    # the already-open fifo fd (see _otel_metrics_fifo_start). Shared by
    # otel_gauge_set/otel_counter_add/otel_histogram_record's batch-mode path.
    # Usage: _otel_metrics_fifo_send <kind: g|c|h> <name> <value> <unit> [key=value ...]
    local kind="$1" name="$2" value="$3" unit="$4" a
    shift 4 2>/dev/null || shift $#
    local line="${kind}	${name}	${value}	${unit}"
    for a in "$@"; do line="${line}	${a}"; done
    # One write(2) call, under PIPE_BUF (4096 on Linux -- see `man 7 pipe`),
    # is what keeps concurrent writers' lines from interleaving mid-message.
    # Refuse rather than silently risk corrupting the stream for every other
    # writer on the same fifo.
    if [ "${#line}" -gt "$_OTEL_METRIC_LINE_MAX" ]; then
        _otel_warn "otel_${kind}_*: line ${#line} bytes exceeds ${_OTEL_METRIC_LINE_MAX}-byte limit (risks non-atomic fifo writes); dropping ${name}"
        return 1
    fi
    printf '%s\n' "$line" >&9
}

_otel_metrics_agg_write_program() {
    # Writes the aggregator's awk program to $1. Kept as a function (not an
    # inline heredoc at the call site) so it's easy to find and audit.
    cat > "$1" <<'OTEL_AGG_AWK'
# Metrics aggregator: reads TAB-separated lines from stdin --
#   kind <TAB> name <TAB> value <TAB> unit <TAB> key=value <TAB> key=value ...
# (kind is "g" gauge, "c" counter, or "h" histogram) or the literal line
# "FLUSH", which serializes everything accumulated since the last flush into
# one OTLP metrics array and writes it, plus a wall-clock ack, to the two
# files given via -v resultfile=... -v ackfile=.... Bucket boundaries for
# histograms come in via -v bounds="0 5 10 ...".
#
# Gauges are last-value-wins per (name,attrs) key, like a real gauge, not an
# accumulating list of every update since the last flush. A gauge key not
# updated since the last flush is dropped (not re-emitted with a stale
# value) -- this is what keeps closed sockets from leaking forever. Counters
# and histograms are cumulative for the aggregator's whole lifetime (like
# the file-based _otel_metrics_flush path) and are never evicted -- a value
# of 0 since startup is still real information, unlike a gauge for a socket
# that no longer exists.
#
# Deliberately avoids systime(): a gawk-only extension, and not in mawk
# either, so not portable across this project's `mawk | gawk` dependency
# (and not available at all in macOS's bundled awk). One `date +%s.%N` call
# per flush -- not per point -- is cheap and correct: every point in one
# tick came from one `ss`-equivalent snapshot at effectively the same
# instant, so one shared timestamp per flush is accurate, not a compromise.
# For the same reason, a counter/histogram series' startTimeUnixNano is set
# from the timestamp of the flush in which it is first seen, not the moment
# of its first call.
function jesc(s) {
    gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s)
    return s
}
function buildattrs(f, n,    i, p, k, v, out) {
    out = "["
    for (i = 5; i <= n; i++) {
        p = index(f[i], "=")
        if (p < 1) continue
        k = substr(f[i], 1, p - 1); v = substr(f[i], p + 1)
        out = out (i > 5 ? "," : "") sprintf("{\"key\":\"%s\",\"value\":{\"stringValue\":\"%s\"}}", jesc(k), jesc(v))
    }
    return out "]"
}
function now_ns(   cmd, nowts, secs, frac) {
    cmd = "date +%s.%N"
    cmd | getline nowts
    close(cmd)
    secs = nowts; sub(/\..*/, "", secs)
    frac = nowts; sub(/^[^.]*\./, "", frac)
    frac = substr(frac "000000000", 1, 9)
    return secs frac
}
function flush_now(   name, key, out, dp, i, b, nk, ns, bcounts, minmax) {
    ns = now_ns()
    out = ""
    # Gauges: last-value-wins, evicted if not touched since the last flush.
    for (name in seen) {
        dp = ""
        nk = nmember[name] + 0
        for (i = 1; i <= nk; i++) {
            key = memberkey[name, i]
            dp = (dp == "" ? "" : dp ",") \
                sprintf("{\"attributes\":%s,\"timeUnixNano\":\"%s\",\"asDouble\":%.17g}", attrsjson[key], ns, val[key])
        }
        out = (out == "" ? "" : out ",") \
            sprintf("{\"name\":\"%s\",\"unit\":\"%s\",\"gauge\":{\"dataPoints\":[%s]}}", name, unit[name], dp)
    }
    # Counters: cumulative since aggregator startup, never evicted.
    for (name in cseen) {
        dp = ""
        nk = cnmember[name] + 0
        for (i = 1; i <= nk; i++) {
            key = cmemberkey[name, i]
            if (!(key in cstart)) cstart[key] = ns
            dp = (dp == "" ? "" : dp ",") \
                sprintf("{\"attributes\":%s,\"startTimeUnixNano\":\"%s\",\"timeUnixNano\":\"%s\",\"asDouble\":%.17g}", \
                    cattrsjson[key], cstart[key], ns, cval[key])
        }
        out = (out == "" ? "" : out ",") \
            sprintf("{\"name\":\"%s\",\"unit\":\"%s\",\"sum\":{\"dataPoints\":[%s],\"aggregationTemporality\":2,\"isMonotonic\":true}}", \
                name, cunit[name], dp)
    }
    # Histograms: cumulative since aggregator startup, never evicted.
    for (name in hseen) {
        dp = ""
        nk = hnmember[name] + 0
        for (i = 1; i <= nk; i++) {
            key = hmemberkey[name, i]
            if (!(key in hstart)) hstart[key] = ns
            bcounts = ""
            for (b = 1; b <= nbounds + 1; b++) bcounts = bcounts (b > 1 ? "," : "") "\"" hbucket[key, b] + 0 "\""
            minmax = sprintf(",\"min\":%.17g,\"max\":%.17g", hmin[key], hmax[key])
            dp = (dp == "" ? "" : dp ",") \
                sprintf("{\"attributes\":%s,\"startTimeUnixNano\":\"%s\",\"timeUnixNano\":\"%s\",\"count\":\"%d\",\"sum\":%.17g%s,\"explicitBounds\":%s,\"bucketCounts\":[%s]}", \
                    hattrsjson[key], hstart[key], ns, hcount[key], hsum[key], minmax, bounds_json, bcounts)
        }
        out = (out == "" ? "" : out ",") \
            sprintf("{\"name\":\"%s\",\"unit\":\"%s\",\"histogram\":{\"dataPoints\":[%s],\"aggregationTemporality\":2}}", \
                name, hunit[name], dp)
    }
    printf "%s", out > resultfile
    close(resultfile)
    print ns > ackfile
    close(ackfile)
    # Evict gauge keys not touched this epoch: a closed socket's last value
    # should stop being reported, not linger forever. Collect first, then
    # delete -- mutating an array while iterating over it is not safe to
    # rely on across awk implementations. Counters/histograms are never
    # evicted (see header comment), so no equivalent pass for them.
    nstale = 0
    for (key in val) if (!(key in curkey)) stale[++nstale] = key
    for (i = 1; i <= nstale; i++) { delete val[stale[i]]; delete attrsjson[stale[i]]; delete stale[i] }
    for (name in seen) {
        for (i = 1; i <= nmember[name]; i++) delete memberkey[name, i]
        delete nmember[name]
    }
    for (name in seen) delete seen[name]
    for (key in curkey) delete curkey[key]
}
BEGIN {
    nbounds = split(bounds, boundsarr, " ")
    bounds_json = "["
    for (i = 1; i <= nbounds; i++) bounds_json = bounds_json (i > 1 ? "," : "") boundsarr[i] + 0
    bounds_json = bounds_json "]"
}
{
    if ($0 == "FLUSH") { flush_now(); next }
    n = split($0, f, "\t")
    if (n < 4) next
    kind = f[1]; name = f[2]; value = f[3] + 0; u = f[4]
    attrs = buildattrs(f, n)
    key = name SUBSEP attrs
    if (kind == "g") {
        if (!(name in seen)) { seen[name] = 1; nmember[name] = 0 }
        if (!(key in curkey)) { curkey[key] = 1; memberkey[name, ++nmember[name]] = key }
        val[key] = value
        attrsjson[key] = attrs
        unit[name] = u
    } else if (kind == "c") {
        if (!(name in cseen)) { cseen[name] = 1; cnmember[name] = 0; cunit[name] = u }
        if (!(key in ckeyseen)) {
            ckeyseen[key] = 1; cmemberkey[name, ++cnmember[name]] = key
            cval[key] = 0; cattrsjson[key] = attrs
        }
        cval[key] += value
    } else if (kind == "h") {
        if (!(name in hseen)) { hseen[name] = 1; hnmember[name] = 0; hunit[name] = u }
        if (!(key in hkeyseen)) {
            hkeyseen[key] = 1; hmemberkey[name, ++hnmember[name]] = key
            hcount[key] = 0; hsum[key] = 0; hattrsjson[key] = attrs
            hmin[key] = value; hmax[key] = value
        }
        hcount[key] += 1
        hsum[key] += value
        if (value < hmin[key]) hmin[key] = value
        if (value > hmax[key]) hmax[key] = value
        bidx = nbounds + 1
        for (i = 1; i <= nbounds; i++) { if (value <= boundsarr[i] + 0) { bidx = i; break } }
        hbucket[key, bidx] += 1
    }
}
OTEL_AGG_AWK
}

_otel_metrics_fifo_start() {
    # Creates the metrics fifo, launches the aggregator reading it, and opens
    # this process's own write fd (9) onto it. Only called from otel_init
    # when OTEL_SHELL_BATCH_MODE=true. Safe to call at most once per
    # _OTEL_TMPDIR.
    _OTEL_METRICS_FIFO="${_OTEL_TMPDIR}/metrics.fifo"
    mkfifo "$_OTEL_METRICS_FIFO" 2>/dev/null || { _otel_warn "mkfifo failed; metrics fifo disabled, falling back to per-file otel_gauge_set/otel_counter_add/otel_histogram_record"; return 1; }
    _otel_metrics_agg_write_program "${_OTEL_TMPDIR}/agg.awk"

    # The aggregator subshell holds its own read-write fd on the fifo so it
    # never sees EOF just because no producer happens to be writing at a
    # given instant (the standard trick for a persistent fifo reader).
    (
        trap - EXIT SIGTERM SIGINT 2>/dev/null
        exec 3<>"$_OTEL_METRICS_FIFO"
        exec awk -v resultfile="${_OTEL_TMPDIR}/metrics.json" -v ackfile="${_OTEL_TMPDIR}/metrics.ack" \
            -v bounds="$_OTEL_HISTO_BOUNDS" -f "${_OTEL_TMPDIR}/agg.awk" <&3
    ) >/dev/null 2>&1 &
    _OTEL_AGG_PID=$!

    # This process's own write side: opened once, kept open for its whole
    # lifetime, so every otel_gauge_set/otel_counter_add/otel_histogram_record
    # call afterward is a single write(2) to an already-open fd -- no
    # per-call open/close.
    exec 9>"$_OTEL_METRICS_FIFO"
    _otel_debug "Metrics aggregator started (PID=${_OTEL_AGG_PID}, fifo=${_OTEL_METRICS_FIFO})"
}

_otel_metrics_fifo_flush() {
    # Tells the aggregator to serialize and hand back everything accumulated
    # since the last flush, waits up to _OTEL_TIMEOUT_S for it to do so, and
    # exports the result via otel_metrics_export_raw. Safe to call even if
    # nothing was ever written (empty result -> otel_metrics_export_raw no-ops).
    [ -n "$_OTEL_METRICS_FIFO" ] || return 0
    local ackfile="${_OTEL_TMPDIR}/metrics.ack" resultfile="${_OTEL_TMPDIR}/metrics.json"
    rm -f "$ackfile"
    printf 'FLUSH\n' >&9 2>/dev/null || return 1

    local waited=0
    while [ ! -s "$ackfile" ]; do
        sleep 0.05
        waited=$(( waited + 1 ))
        # ~0.05s * 20 per second of _OTEL_TIMEOUT_S
        if [ "$waited" -ge "$(( _OTEL_TIMEOUT_S * 20 ))" ]; then
            _otel_warn "metrics aggregator did not acknowledge flush within ${_OTEL_TIMEOUT_S}s; is PID ${_OTEL_AGG_PID} still alive?"
            return 1
        fi
    done
    # "Nothing to export this tick" is success, not failure -- must not be
    # the function's last exit status, or a caller wrapping this in a plain
    # `&&` chain (as the background timer loop does) kills itself the next
    # time a tick happens to have no new data, under `set -e`.
    if [ -s "$resultfile" ]; then
        otel_metrics_export_raw "$(cat "$resultfile")"
    fi
    return 0
}

_otel_metrics_flush() {
    # Export accumulated metrics in chunks of at most _OTEL_METRICS_MAX_BATCH series.
    #  - counters/histograms are cumulative and exported every time;
    #  - gauges are exported only if updated since the last flush (they are moved
    #    out of the live directory first, so a concurrent update is never lost),
    #    unless OTEL_SHELL_GAUGE_KEEP=true.
    # find (not a bare glob) so zsh doesn't abort on an unmatched pattern.
    local mdir="${_OTEL_TMPDIR}/metrics"
    [ -d "$mdir" ] || return 0
    local lock="${_OTEL_TMPDIR}/metrics_flush.lock"
    mkdir "$lock" 2>/dev/null || return 0

    local gdir="${_OTEL_TMPDIR}/gtake_$$"
    mkdir -p "$gdir"
    if [ "$_OTEL_GAUGE_KEEP" = "1" ]; then
        find "$mdir" -maxdepth 1 -type f -name 'g_*' 2>/dev/null | \
            xargs sh -c 'd="$1"; shift; [ $# -gt 0 ] && cp "$@" "$d"/' sh "$gdir"
    else
        find "$mdir" -maxdepth 1 -type f -name 'g_*' 2>/dev/null | \
            xargs sh -c 'd="$1"; shift; [ $# -gt 0 ] && mv "$@" "$d"/' sh "$gdir"
    fi

    # Series JSON is appended to a chunk FILE (printf >> is O(1)); building it with
    # chunk="${chunk}${piece}" is quadratic and costs seconds for hundreds of series.
    local cfile="${_OTEL_TMPDIR}/mchunk_$$" n=0 f rc=0 d chunk
    : > "$cfile"
    for d in "$gdir" "$mdir"; do
        local pat='g_*'; [ "$d" = "$mdir" ] && pat='[ch]_*'
        for f in $(find "$d" -maxdepth 1 -type f -name "$pat" 2>/dev/null); do
            _otel_metric_load "$f" || continue
            case "${f##*/}" in
                g_*) _otel_gauge_json_v     || continue ;;
                c_*) _otel_counter_json_v   || continue ;;
                h_*) _otel_histogram_json_v ;;
            esac
            if [ "$n" -eq 0 ]; then printf '%s' "$_OTEL_MJ" >> "$cfile"; else printf ',%s' "$_OTEL_MJ" >> "$cfile"; fi
            n=$(( n + 1 ))
            if [ "$n" -ge "$_OTEL_METRICS_MAX_BATCH" ]; then
                chunk=$(cat "$cfile")
                _otel_metrics_export_chunk "$chunk" || rc=1
                : > "$cfile"; n=0
            fi
        done
    done
    if [ "$n" -gt 0 ]; then
        chunk=$(cat "$cfile")
        _otel_metrics_export_chunk "$chunk" || rc=1
    fi
    rm -f "$cfile"

    rm -rf "$gdir"
    rmdir "$lock" 2>/dev/null
    return $rc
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
    [ -n "$_OTEL_METRICS_FIFO" ] && _otel_metrics_fifo_flush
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
        rm -rf "${_OTEL_TMPDIR}/flush.lock" "${_OTEL_TMPDIR}/metrics_flush.lock"
    fi

    # Warn about unclosed spans
    if [ -d "${_OTEL_TMPDIR}/spans" ]; then
        local unclosed
        unclosed=$(ls "${_OTEL_TMPDIR}/spans" 2>/dev/null | wc -l | tr -d ' ')
        [ "${unclosed:-0}" -gt 0 ] && \
            _otel_warn "${unclosed} span(s) were not closed before script exit"
    fi

    # Flush remaining telemetry (includes the metrics aggregator, if active)
    [ "$_OTEL_INITIALIZED" = "1" ] && otel_flush

    # Stop the metrics aggregator only after that final flush has had its
    # answer -- it's the one process holding the state we just asked it to
    # hand back.
    if [ -n "$_OTEL_AGG_PID" ]; then
        exec 9>&- 2>/dev/null
        kill "$_OTEL_AGG_PID" 2>/dev/null
        wait "$_OTEL_AGG_PID" 2>/dev/null || true
        _OTEL_AGG_PID=""
    fi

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
        set +e +o pipefail 2>/dev/null
        elapsed=0; melapsed=0
        while :; do
            sleep 1
            if ! kill -0 "$parent" 2>/dev/null; then
                # Parent died without running its exit handler (e.g. SIGKILL):
                # drain what is queued, then stop so we never leak.
                rm -rf "${_OTEL_TMPDIR}/flush.lock" "${_OTEL_TMPDIR}/metrics_flush.lock"
                _otel_logs_flush 2>/dev/null
                _otel_metrics_flush 2>/dev/null
                if [ -n "$_OTEL_METRICS_FIFO" ]; then
                    _otel_metrics_fifo_flush 2>/dev/null
                    # The parent is gone and won't run _otel_shutdown, so
                    # this daemon is the aggregator's only remaining owner --
                    # without this it would sit forever holding the fifo
                    # open, waiting for input nobody will ever send again.
                    [ -n "$_OTEL_AGG_PID" ] && kill "$_OTEL_AGG_PID" 2>/dev/null
                fi
                exit 0
            fi
            elapsed=$((elapsed + 1)); melapsed=$((melapsed + 1))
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
                elapsed=0
            fi
            if [ "$melapsed" -ge "$_OTEL_METRIC_INTERVAL_S" ]; then
                _otel_metrics_flush 2>/dev/null
                [ -n "$_OTEL_METRICS_FIFO" ] && _otel_metrics_fifo_flush 2>/dev/null
                melapsed=0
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
    #   OTEL_METRIC_EXPORT_INTERVAL         - batch mode: ms between metric exports (default 60000)
    #   OTEL_SHELL_METRICS_MAX_BATCH        - max metric series per export request (default 500)
    #   OTEL_SHELL_GAUGE_KEEP               - "true": re-export gauges every interval even if
    #                                         not updated (default: only if updated)
    #   OTEL_SHELL_METRIC_LINE_MAX          - batch mode: max bytes per otel_gauge_set/
    #                                         otel_counter_add/otel_histogram_record fifo
    #                                         line before it's dropped with a warning
    #                                         (default: 4000; keep under Linux's 4096-byte
    #                                         PIPE_BUF, see _otel_metrics_fifo_send)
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
    local mi_ms="${OTEL_METRIC_EXPORT_INTERVAL:-60000}"
    _OTEL_METRIC_INTERVAL_S=$(awk -v ms="$mi_ms" 'BEGIN{printf "%d", (ms+999)/1000}')
    [ "$_OTEL_METRIC_INTERVAL_S" -lt 1 ] && _OTEL_METRIC_INTERVAL_S=1
    _OTEL_METRICS_MAX_BATCH="${OTEL_SHELL_METRICS_MAX_BATCH:-500}"
    _otel_is_true "${OTEL_SHELL_GAUGE_KEEP:-false}" && _OTEL_GAUGE_KEEP=1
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

    # Must be set before forking the background daemon below: that fork
    # copies this shell's variables as of the fork instant, so if this were
    # set after, the daemon subshell's own copy of _OTEL_INITIALIZED would be
    # stuck at "0" forever -- and every guard of the form
    # `[ "$_OTEL_INITIALIZED" = "0" ] && otel_init` (e.g. in
    # otel_metrics_export_raw) would re-run otel_init from *inside* the
    # daemon, recursively spawning another tmpdir/fifo/aggregator/daemon.
    _OTEL_INITIALIZED=1

    # Optionally start background flush daemon
    # Set OTEL_SHELL_BATCH_MODE=true to enable buffered batching
    if _otel_is_true "${OTEL_SHELL_BATCH_MODE:-false}"; then
        _OTEL_BATCH_MODE=1
        _OTEL_METRIC_LINE_MAX="${OTEL_SHELL_METRIC_LINE_MAX:-4000}"
        # Before the timer daemon: it inherits fd 9 (opened in
        # _otel_metrics_fifo_start) only if this runs first.
        _otel_metrics_fifo_start
        _otel_start_background_flush
    fi

    _otel_debug "OTel Shell SDK ${_OTEL_VERSION} initialized (service=${_OTEL_SERVICE_NAME}, logs=${_OTEL_LOGS_EXPORTER}, traces=${_OTEL_TRACES_EXPORTER}, metrics=${_OTEL_METRICS_EXPORTER})"
}
