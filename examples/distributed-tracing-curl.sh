#!/usr/bin/env bash
# =============================================================================
# distributed-tracing-curl.sh — OTel Shell SDK: distributed tracing with curl
#
# Demonstrates the two ways to carry a trace across an HTTP call made with
# curl, so a span started here links up with whatever the server on the
# other end reports:
#
#   1. Explicit:  start a span, read its W3C traceparent, and hand it to curl
#      yourself with -H.
#   2. Alias:     wrap curl in a shell function/alias that injects the
#      traceparent header automatically, for every call, no -H needed.
#
# Usage:
#   OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4318 \
#   OTEL_SERVICE_NAME=my-curl-demo \
#   bash examples/distributed-tracing-curl.sh [url]
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
. "${SCRIPT_DIR}/../otel.sh"

export OTEL_SERVICE_NAME="${OTEL_SERVICE_NAME:-shell-curl-trace-example}"
export OTEL_EXPORTER_OTLP_ENDPOINT="${OTEL_EXPORTER_OTLP_ENDPOINT:-http://localhost:4318}"

otel_init

URL="${1:-https://httpbin.org/get}"

# ---------------------------------------------------------------------------
# Part 1: start a span, build the traceparent for it, pass it to curl by hand
#
# A span's context is NOT automatically sent with HTTP requests — curl has no
# idea otel.sh exists. You must put the current trace/span IDs on the wire
# yourself, as the W3C `traceparent` request header, so the receiving service
# can continue the same trace.
# ---------------------------------------------------------------------------

otel_span_start "http-get" "CLIENT"
http_span="$_OTEL_SPAN_ID"    # save before any nested span overwrites it

otel_span_set_attr "$http_span" "http.method"  "GET"
otel_span_set_attr "$http_span" "http.url"     "$URL"
otel_span_set_attr "$http_span" "rpc.system"   "http"

# otel_context_inject exports TRACEPARENT from the *active* span (here,
# http_span) in the standard "00-<trace_id>-<span_id>-<flags>" format.
otel_context_inject
echo "traceparent: ${TRACEPARENT}"

http_status=$(curl -sS -o /tmp/curl-body.$$ -w '%{http_code}' \
    -H "traceparent: ${TRACEPARENT}" \
    "$URL")
rc=$?
rm -f /tmp/curl-body.$$

otel_span_set_attr "$http_span" "http.status_code" "${http_status:-0}"

if [ "$rc" -eq 0 ] && [ "${http_status:-0}" -lt 400 ]; then
    otel_span_end "$http_span" "OK"
else
    otel_span_add_event "$http_span" "exception" \
        "exception.type=CurlError" \
        "exception.message=curl exit ${rc}, http ${http_status:-0}"
    otel_span_end "$http_span" "ERROR" "request failed"
fi

# ---------------------------------------------------------------------------
# Part 2: an alias/function that injects traceparent into every curl call
#
# Define this once (e.g. in your shell rc or a shared script) after sourcing
# otel.sh and calling otel_init. Every call to `curl` then automatically
# carries whatever span is active at call time — no -H needed at call sites.
#
# A shell *function* is used instead of a plain `alias` because an alias
# can't be exported to subshells/scripts the way a function can (`export -f`
# in bash), and because it needs to run otel_context_inject before building
# the argument list.
# ---------------------------------------------------------------------------

curl() {
    otel_context_inject   # refresh TRACEPARENT from whatever span is active now
    command curl -H "traceparent: ${TRACEPARENT:-}" "$@"
}
# bash only; zsh picks up shadowing functions without export -f
[ "$_OTEL_SHELL" = "bash" ] && export -f curl

otel_span_start "http-get-aliased" "CLIENT"
alias_span="$_OTEL_SPAN_ID"
otel_span_set_attr "$alias_span" "http.method" "GET"
otel_span_set_attr "$alias_span" "http.url"    "$URL"

# No -H here: the wrapped `curl` above injects traceparent for the span
# that is active right now (alias_span), picked up via otel_context_inject.
curl -sS -o /dev/null -w 'status=%{http_code}\n' "$URL"

otel_span_end "$alias_span" "OK"

# ---------------------------------------------------------------------------
# otel_flush is called automatically on EXIT; explicit call here for clarity
# ---------------------------------------------------------------------------
otel_flush

echo "Trace sent to ${OTEL_EXPORTER_OTLP_ENDPOINT}/v1/traces"
echo "Active trace ID: ${_OTEL_TRACE_ID:-none}"
