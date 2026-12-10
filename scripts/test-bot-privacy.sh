#!/usr/bin/env bash
# Offline regression for the public GitHub Actions bot log boundary.
# Untrusted API error bodies must never appear in stdout or stderr. A failed
# request must yield an empty answer so handlers cannot post error diagnostics.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

bot=.github/scripts/bot.sh
MAX_CHARS=8000
DEEPSEEK_API_KEY=synthetic-test-key
# Variables are consumed by dynamically extracted functions.
export MAX_CHARS DEEPSEEK_API_KEY

# Evaluate only the real logger and API function, not event dispatch.
eval "$(sed -n -e '/^log()/p' -e '/^ask_model()/,/^}$/p' "$bot")"
[ "$(type -t ask_model)" = function ] || { echo 'ask_model missing' >&2; exit 1; }
[ "$(type -t log)" = function ] || { echo 'log missing' >&2; exit 1; }

# Function mock prevents real HTTP requests and credentials.
curl() {
  case "$MOCK_CURL_RESPONSE" in
    error) printf '%s\n' '{"error":{"message":"SYNTHETIC_PRIVATE_MARKER"}}' ;;
    valid) printf '%s\n' '{"choices":[{"message":{"content":"synthetic safe reply"}}]}' ;;
    transport) printf '%s\n' '{"choices":[{"message":{"content":"SYNTHETIC_PRIVATE_MARKER"}}]}'; printf '%s\n' SYNTHETIC_PRIVATE_MARKER >&2; return 22 ;;
    nonstring) printf '%s\n' '{"choices":[{"message":{"content":{"value":"SYNTHETIC_PRIVATE_MARKER"}}}]}' ;;
    multidoc) printf '%s\n' '{"choices":[{"message":{"content":{"value":"SYNTHETIC_PRIVATE_MARKER"}}}]}' '{"choices":[{"message":{"content":"synthetic safe reply"}}]}' ;;
    two_valid) printf '%s\n' '{"choices":[{"message":{"content":"SYNTHETIC_PRIVATE_MARKER"}}]}' '{"choices":[{"message":{"content":"synthetic safe reply"}}]}' ;;
    trailing_invalid) printf '%s\n' '{"choices":[{"message":{"content":"SYNTHETIC_PRIVATE_MARKER"}}]}' '{' ;;
    *) return 22 ;;
  esac
}

stderr_file=$(mktemp)
trap 'rm -f "$stderr_file"' EXIT

MOCK_CURL_RESPONSE=error
output=$(ask_model 'system' 'user payload' 2>"$stderr_file")
[ -z "$output" ] || { echo 'API failure became a comment response' >&2; exit 1; }
if grep -Fq 'SYNTHETIC_PRIVATE_MARKER' "$stderr_file"; then
  echo 'untrusted API error leaked to public diagnostics' >&2
  exit 1
fi
grep -Fq 'response omitted' "$stderr_file" || {
  echo 'sanitized API error diagnostic missing' >&2
  exit 1
}

for MOCK_CURL_RESPONSE in transport nonstring multidoc two_valid trailing_invalid; do
  output=$(ask_model 'system' 'user payload' 2>"$stderr_file") || {
    echo 'model failure must return normally with no answer' >&2
    exit 1
  }
  [ -z "$output" ] || { echo 'invalid response became a comment' >&2; exit 1; }
  if grep -Fq 'SYNTHETIC_PRIVATE_MARKER' "$stderr_file"; then
    echo 'untrusted API failure leaked to public diagnostics' >&2
    exit 1
  fi
  grep -Fq 'response omitted' "$stderr_file" || {
    echo 'sanitized API error diagnostic missing' >&2
    exit 1
  }
done

MOCK_CURL_RESPONSE=valid
output=$(ask_model 'system' 'user payload' 2>"$stderr_file")
[ "$output" = 'synthetic safe reply' ] || { echo 'normal model answer changed' >&2; exit 1; }

# Test the real inner-response parser without executing the event handler.
eval "$(sed -n '/^parse_triage()/,/^}$/p' "$bot")"
[ "$(type -t parse_triage)" = function ] || { echo 'parse_triage missing' >&2; exit 1; }
for valid in '{"comment":"","labels":["bug"]}' '{"comment":"safe reply","labels":[]}'; do
  output=$(parse_triage "$valid" 2>"$stderr_file") || exit 1
  [ "$output" = "$valid" ] || { echo 'valid triage changed' >&2; exit 1; }
done
for invalid in \
  '{"comment":{"value":"SYNTHETIC_PRIVATE_MARKER"},"labels":[]}' \
  '{"comment":"ok","labels":[{"value":"SYNTHETIC_PRIVATE_MARKER"}]}' \
  '{"comment":"ok","labels":[]}{"comment":"other","labels":[]}' \
  '{"comment":"SYNTHETIC_PRIVATE_MARKER","labels":[]} {' \
  '{"comment":"ok"}' 'null' '[]'; do
  if output=$(parse_triage "$invalid" 2>"$stderr_file"); then
    echo 'invalid triage accepted' >&2; exit 1
  fi
  [ -z "$output" ] && [ ! -s "$stderr_file" ] || {
    echo 'invalid triage emitted untrusted diagnostics' >&2; exit 1
  }
done

# The event handler must never echo the complete model response into logs.
if grep -Eq 'log "raw (json|response):' "$bot"; then
  echo 'untrusted model output logging reintroduced' >&2
  exit 1
fi

# Raw parsed label values are model-controlled until apply_labels filters them.
if grep -Eq 'log .*\$\{?reply_labels' "$bot"; then
  echo 'unfiltered model label logging reintroduced' >&2
  exit 1
fi

# A PR-triggered workflow has access to the bot's model secret on trusted
# same-repository PRs. Never execute a checkout of the PR merge/head ref.
# Keep checkout credentials out of the workspace: gh uses GH_TOKEN instead.
workflow=.github/workflows/bot.yml
checkout_count=$(grep -c -- '- uses: actions/checkout@' "$workflow")
[ "$checkout_count" -eq 1 ] || {
  echo 'unexpected checkout step in privileged bot workflow' >&2
  exit 1
}
grep -Fqx '          ref: ${{ github.event.repository.default_branch }}' "$workflow" || {
  echo 'bot checkout must pin the trusted default branch' >&2
  exit 1
}
grep -Fqx '          persist-credentials: false' "$workflow" || {
  echo 'bot checkout must not persist an authenticated git credential' >&2
  exit 1
}
if grep -Eq 'ref:.*(pull_request\.head|refs/pull/)' "$workflow"; then
  echo 'untrusted PR checkout in privileged bot workflow' >&2
  exit 1
fi

# Test the real publication function with a mocked GitHub CLI. Successful
# and failed API responses can both contain the submitted comment body.
eval "$(sed -n '/^post_comment()/,/^}$/p' "$bot")"
[ "$(type -t post_comment)" = function ] || exit 1
repo=Cenn0/ARTEX
FOOTER='synthetic footer'
comment_capture=$(mktemp)
trap 'rm -f "$stderr_file" "$comment_capture"' EXIT
gh() {
  [ "$*" = "api --method POST repos/$repo/issues/42/comments --input -" ] || return 98
  cat > "$comment_capture" || return 99
  printf '%s\n' SYNTHETIC_PRIVATE_MARKER
  printf '%s\n' SYNTHETIC_PRIVATE_MARKER >&2
  return "$MOCK_GH_STATUS"
}
MOCK_GH_STATUS=0
comment=$'literal -n\n"quoted" \\ backslash'
output=$(post_comment 42 "$comment" 2>"$stderr_file") || exit 1
[ -z "$output" ] && [ ! -s "$stderr_file" ] || {
  echo 'successful comment publication leaked diagnostics' >&2; exit 1;
}
# Decode the captured request independently; the sentinel preserves trailing newlines.
expected=$(printf '%s\n\n%s\n.' "$comment" "$FOOTER")
[ "$(jq -e -r -j '.body + "."' "$comment_capture")" = "$expected" ] || {
  echo 'comment body changed' >&2; exit 1;
}
MOCK_GH_STATUS=1
if output=$(post_comment 42 "$comment" 2>"$stderr_file"); then
  echo 'failed comment publication reported success' >&2; exit 1
fi
[ -z "$output" ] && [ "$(cat "$stderr_file")" = '[bot] comment publication failed' ] || {
  echo 'failed comment publication leaked diagnostics' >&2; exit 1;
}

echo 'ok: bot redacts diagnostics and checks out trusted workflow code'
