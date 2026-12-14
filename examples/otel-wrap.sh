#!/usr/bin/env bash
# =============================================================================
# otel-wrap.sh — run any command and ship its stdout/stderr to OTLP as logs
#
# Usage:   otel-wrap.sh <command> [args...]
#
# - stdout lines -> INFO, stderr lines -> WARN (attribute log.iostream=stdout|stderr)
# - Output is also passed through unchanged, so `kubectl logs` keeps working
# - Exit code of the wrapped command is preserved (init containers still fail correctly)
# - Batched by default: exports every OTEL_BLRP_SCHEDULE_DELAY ms or every
#   OTEL_BLRP_MAX_EXPORT_BATCH_SIZE lines, whichever comes first
#
# Env: all standard OTEL_* variables (see otel.sh), plus
#   OTEL_SH                  path to otel.sh (default: ../otel.sh next to this script)
#   OTEL_WRAP_STDERR_SEVERITY severity for stderr lines (default: WARN)
# =============================================================================

[ $# -eq 0 ] && { echo "usage: ${0##*/} <command> [args...]" >&2; exit 64; }

_here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
export OTEL_SHELL_BATCH_MODE="${OTEL_SHELL_BATCH_MODE:-true}"
. "${OTEL_SH:-${_here}/../otel.sh}"
otel_init

pump() {  # $1 = stream name, $2 = severity
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$1" = stderr ]; then printf '%s\n' "$line" >&2; else printf '%s\n' "$line"; fi
        [ -z "$line" ] && continue
        otel_log "$2" "$line" "log.iostream=$1"
    done
}

rc_file=$(mktemp "${TMPDIR:-/tmp}/otel_wrap_rc_XXXXXX")
otel_log_info "command starting" "process.command_line=$*"

# fd swap: stderr -> pump(stderr), stdout -> pump(stdout); the exit code goes via a file
{ { "$@"; echo $? > "$rc_file"; } 2>&1 1>&3 | pump stderr "${OTEL_WRAP_STDERR_SEVERITY:-WARN}"; } 3>&1 | pump stdout INFO

rc=$(cat "$rc_file" 2>/dev/null); rm -f "$rc_file"
rc="${rc:-1}"
if [ "$rc" -eq 0 ]; then
    otel_log_info  "command finished" "process.exit.code=$rc"
else
    otel_log_error "command failed"   "process.exit.code=$rc"
fi
otel_flush
exit "$rc"
