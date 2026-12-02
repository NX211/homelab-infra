#!/usr/bin/env bash
# Fixture tests for stale-degraded.jq. Run: scripts/test-stale-degraded.sh
set -euo pipefail
cd "$(dirname "$0")"

CUTOFF="2026-12-02T22:50:00Z"
fail=0

# check <name> <tree-json> <expected-stale> <expected-blocking-count>
check() {
  local got
  got=$(jq -c --arg cutoff "$CUTOFF" -f stale-degraded.jq <<<"$2" | jq -c '[.stale, (.blocking | length)]')
  if [ "$got" = "[$3,$4]" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: [stale, blocking] = $got (want [$3,$4])"
    fail=1
  fi
}

cj() { echo "{\"kind\":\"CronJob\",\"name\":\"$1\",\"namespace\":\"staging\",\"health\":{\"status\":\"$2\"}}"; }
job() { echo "{\"kind\":\"Job\",\"name\":\"$1\",\"namespace\":\"staging\",\"createdAt\":\"$3\",\"health\":{\"status\":\"$2\"},\"parentRefs\":[{\"kind\":\"CronJob\",\"name\":\"$4\",\"namespace\":\"staging\"}]}"; }
dep() { echo "{\"kind\":\"Deployment\",\"name\":\"web\",\"namespace\":\"staging\",\"health\":{\"status\":\"$1\"}}"; }

check "pre-bump failed cron is stale" \
  "{\"nodes\":[$(cj daily Degraded),$(job daily-1 Degraded 2026-12-02T13:30:00Z daily),$(dep Healthy)]}" \
  '["CronJob/daily","Job/daily-1"]' 0

check "post-bump failure blocks" \
  "{\"nodes\":[$(cj q Degraded),$(job q-1 Degraded 2026-12-02T22:45:00Z q),$(job q-2 Degraded 2026-12-02T23:00:00Z q)]}" \
  '["Job/q-1"]' 2

check "newest job succeeded after bump: old failure is stale, cron not degraded" \
  "{\"nodes\":[$(cj q Healthy),$(job q-1 Degraded 2026-12-02T22:45:00Z q),$(job q-2 Healthy 2026-12-02T23:00:00Z q)]}" \
  '["Job/q-1"]' 0

check "degraded cron with no jobs in the tree blocks" \
  "{\"nodes\":[$(cj gone Degraded)]}" \
  '[]' 1

check "anything else unhealthy blocks" \
  "{\"nodes\":[$(cj daily Degraded),$(job daily-1 Degraded 2026-12-02T13:30:00Z daily),$(dep Progressing)]}" \
  '["CronJob/daily","Job/daily-1"]' 1

check "fractional-second timestamps parse" \
  "{\"nodes\":[$(job x Degraded 2026-12-02T22:49:59.123Z cx)]}" \
  '["Job/x"]' 0

check "a standalone (hook) Job is never stale" \
  '{"nodes":[{"kind":"Job","name":"seed","namespace":"staging","createdAt":"2026-12-02T13:00:00Z","health":{"status":"Degraded"}}]}' \
  '[]' 1

check "empty tree" '{"nodes":[]}' '[]' 0

exit $fail
