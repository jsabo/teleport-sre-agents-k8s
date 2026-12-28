#!/usr/bin/env bash
# Drives the demo end to end with no manual waiting: pauses the schedule,
# breaks the workloads, and fires agent/check-now.yaml again and again,
# approving every pending request in between, until every workload is
# healthy. Run from anywhere:
#
#   demo/run-demo.sh
#
# Needs kubectl, tsh and jq, already signed in and pointed at the cluster
# (see the Quickstart). Override CONTEXT or NAMESPACE as environment
# variables for a cluster other than the quickstart's, or SCENARIOS for a
# subset of demo/scenarios/ instead of all six, e.g.:
#
#   SCENARIOS="demo/scenarios/oomkill.yaml demo/scenarios/image-pull.yaml" demo/run-demo.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

CONTEXT="${CONTEXT:-kind-kind}"
NAMESPACE="${NAMESPACE:-sre-agent}"
SCENARIOS="${SCENARIOS:-demo/scenarios/}"
POLL_SECONDS="${POLL_SECONDS:-2}"
STAGE_TIMEOUT_SECONDS="${STAGE_TIMEOUT_SECONDS:-240}"
MAX_RUNS=4

log() { printf '\n==> %s\n' "$*"; }

resume_schedule() {
  log "Resuming the schedule, if it exists"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" patch scheduledhealthcheck sre-agent \
    --type=merge -p '{"spec":{"enabled":true}}' >/dev/null 2>&1 || true
}
trap resume_schedule EXIT

run_check_now() {
  local name phase waited=0
  name=$(kubectl --context "$CONTEXT" create -f agent/check-now.yaml -o jsonpath='{.metadata.name}')
  log "Started $name, waiting for it to complete"
  while true; do
    phase=$(kubectl --context "$CONTEXT" -n "$NAMESPACE" get healthcheck "$name" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$phase" = "Completed" ] && break
    if [ "$waited" -ge "$STAGE_TIMEOUT_SECONDS" ]; then
      echo "Timed out waiting for $name to complete" >&2
      exit 1
    fi
    sleep "$POLL_SECONDS"
    waited=$((waited + POLL_SECONDS))
  done
  log "$name: $(kubectl --context "$CONTEXT" -n "$NAMESPACE" get healthcheck "$name" -o jsonpath='{.status.result}')"
  kubectl --context "$CONTEXT" -n "$NAMESPACE" get healthcheck "$name" -o jsonpath='{.status.message}'
  printf '\n'
}

approve_all_pending() {
  local pending
  pending=$(tsh request ls --format=json | jq -r '.[] | select(.spec.state==1) | .metadata.name')
  if [ -z "$pending" ]; then
    log "No pending requests to approve"
    return
  fi
  log "Approving: $pending"
  xargs -I{} tsh request review --approve --reason="demo" {} <<<"$pending"
}

workloads_healthy() {
  local total ready
  total=$(kubectl --context "$CONTEXT" get pods -A -l demo=workload -o json | jq '.items | length')
  ready=$(kubectl --context "$CONTEXT" get pods -A -l demo=workload -o json | jq \
    '[.items[] | select(.status.phase == "Running" and
      (.status.containerStatuses // [] | length > 0) and
      (.status.containerStatuses | all(.ready)))] | length')
  [ "$total" -gt 0 ] && [ "$total" = "$ready" ]
}

log "Pausing the schedule, if it exists"
kubectl --context "$CONTEXT" -n "$NAMESPACE" patch scheduledhealthcheck sre-agent \
  --type=merge -p '{"spec":{"enabled":false}}' 2>/dev/null || true

log "Breaking the workloads: $SCENARIOS"
read -ra scenario_files <<<"$SCENARIOS"
flags=()
for f in "${scenario_files[@]}"; do flags+=(-f "$f"); done
kubectl --context "$CONTEXT" apply "${flags[@]}"

run=0
while true; do
  run=$((run + 1))
  log "Run $run"
  run_check_now
  approve_all_pending
  workloads_healthy && break
  [ "$run" -ge "$MAX_RUNS" ] && break
done

if workloads_healthy; then
  log "All six workloads are healthy after $run run(s)"
  kubectl --context "$CONTEXT" get pods -A -l demo=workload
else
  echo "Workloads are still unhealthy after $MAX_RUNS runs;" \
    "check 'kubectl --context $CONTEXT -n $NAMESPACE get healthchecks'" >&2
  exit 1
fi
