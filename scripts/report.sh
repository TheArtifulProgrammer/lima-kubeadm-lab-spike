#!/usr/bin/env bash
# report.sh probe | s-l1
#   probe: facts.jsonl -> probe.json (answers to the open questions) + step summary. Always exits 0.
#   s-l1:  results.d/*.json + cycles.jsonl -> results.json (criteria, verdict) + step summary.
#          Exits 1 on RED.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
mode=${1:?probe|s-l1}
touch "$OUT/facts.jsonl"
jq -s 'reduce .[] as $l ({}; .[$l.s][$l.k] = $l.v)' "$OUT/facts.jsonl" >"$WORK/facts-merged.json"
for f in runner kvm disk; do [ -s "$OUT/$f.json" ] || echo '{}' >"$OUT/$f.json"; done

if [ "$mode" = probe ]; then
  jq -n --slurpfile f "$WORK/facts-merged.json" --slurpfile r "$OUT/runner.json" --slurpfile k "$OUT/kvm.json" \
    --slurpfile d "$OUT/disk.json" --arg run "${GITHUB_RUN_ID:-0}" --arg sample "${SAMPLE:-0}" --arg sha "${GITHUB_SHA:-}" \
    -f "$ROOT/jq/probe-answers.jq" >"$OUT/probe.json"
  {
    jq -r '"### Probe sample \(.run.sample): \(.runner.pool // "?") \(.runner.vendor // "?"), \(.runner.nproc // "?") vCPU, \(.runner.memMiB // "?") MiB, kernel \(.runner.kernel // "?"), KVM usable \(.facts.P1.kvmUsable // "?")",
      "",
      "Decisions: lab_net = **\(.decisions.labNet)**, reset recipe = **\(.decisions.recipe)**",
      "",
      "| Step | Status | Seconds |", "|---|---|---|",
      (.steps | to_entries[] | "| \(.key) | \(.value.status) | \(.value.seconds) |"),
      "",
      "| Question | Answer (this sample) |", "|---|---|",
      (.answers | to_entries[] | "| \(.key) | \(.value | gsub("\\|"; "/")) |"),
      "",
      "RAM per VM: \(.ram | tojson)",
      "",
      "Artifact: probe-\(.run.id)-\(.run.sample) (probe.json, facts.jsonl, logs/)"' "$OUT/probe.json"
  } | summary
  jq -c '{decisions, answers}' "$OUT/probe.json"
  exit 0
fi

# ------------------------------------------------------------------------------------- s-l1 --
touch "$OUT/cycles.jsonl"
# Host memory and swap over the whole job, from the background sampler (host-sampler.csv).
awk -F, 'NR==2{si0=$4; so0=$5}
  NR>1 && $2!=""{n++; if(ma==""||$2+0<ma)ma=$2+0; if(sf==""||$3+0<sf)sf=$3+0; si=$4; so=$5}
  END{if(n) printf "{\"samples\":%d,\"memAvailMinMiB\":%d,\"swapFreeMinMiB\":%d,\"swapInPages\":%d,\"swapOutPages\":%d}\n", n, ma/1024, sf/1024, si-si0, so-so0; else print "{}"}' \
  "$OUT/host-sampler.csv" >"$WORK/host.json" 2>/dev/null || echo '{}' >"$WORK/host.json"
jq -n --slurpfile f "$WORK/facts-merged.json" --slurpfile r "$OUT/runner.json" --slurpfile k "$OUT/kvm.json" \
  --slurpfile d "$OUT/disk.json" --slurpfile c "$OUT/cycles.jsonl" --slurpfile h "$WORK/host.json" \
  --arg run "${GITHUB_RUN_ID:-0}" --arg attempt "${GITHUB_RUN_ATTEMPT:-1}" --arg sha "${GITHUB_SHA:-}" \
  --arg label "${RUNNER_LABEL:-ubuntu-24.04}" --argjson cfg "$(cat "$OUT/config.json" 2>/dev/null || echo '{}')" \
  -f "$ROOT/jq/verdict.jq" >"$OUT/results.json"
{
  jq -r '"### S-L1 \(.verdict) on \(.run.runner.pool // "?") \(.run.runner.vendor // "?"), \(.run.runner.nproc // "?") vCPU / \(.run.runner.memMiB // "?") MiB, KVM \(.run.runner.kvm.present // "?")",
    "",
    "| Criterion | Result | Evidence |", "|---|---|---|",
    (.criteria | to_entries[] | "| \(.key) | \(.value.result) | \(.value.evidence | gsub("\\|"; "/")) |"),
    "",
    "| n | kind | aged s | apply max s | SSH back max s | clock pre min s | clock post max s | Ready s | workload s | flapped | identity | pass |",
    "|---|---|---|---|---|---|---|---|---|---|---|---|",
    (.cycles[] | "| \(.n) | \(.kind) | \(.agedS) | \(.applyMaxS) | \(.sshBackMaxS) | \(.offsetPreMinS) | \(.offsetPostMaxAbsS) | \(.readyS) | \(.workloadS) | \(.flapped) | \(.identityOk) | \(.pass) |"),
    "",
    "| VM | configured MiB | guest total MiB | used after Ready MiB | available min MiB | QEMU RSS max MiB |", "|---|---|---|---|---|---|",
    (.ram.perVm | to_entries[] | "| \(.key) | \(.value.configuredMiB) | \(.value.guestTotalMiB) | \(.value.usedAfterReadyMiB) | \(.value.availableMinMiB) | \(.value.qemuRssMaxMiB) |"),
    "",
    "Host: MemAvailable min \(.ram.host.memAvailMinMiB // "n/a") MiB, used max \(.ram.host.usedMaxMiB // "n/a") MiB, swap-in \(.ram.host.swapInPages // "n/a") pages, swap-out \(.ram.host.swapOutPages // "n/a") pages over \(.ram.host.samples // 0) samples",
    "",
    "Artifact: s-l1-\(.run.id)-\(.run.attempt)"' "$OUT/results.json"
} | summary
v=$(jq -r .verdict "$OUT/results.json")
echo "verdict: $v"
if [ "$v" = RED ]; then echo "::error::S-L1 verdict RED (see results.json and the step summary)"; exit 1; fi
