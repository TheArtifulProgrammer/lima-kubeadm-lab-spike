#!/usr/bin/env bash
# Smoke tests for the jq programs, with small inline fixtures. Runs in the lint workflow.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# nodes-ok.jq: one Ready node with a fresh lease -> true; stale lease -> false; tainted -> false.
cat >"$T/nodes.json" <<'EOF'
{"items":[{"metadata":{"name":"n1"},"status":{"conditions":[{"type":"Ready","status":"True"}]},"spec":{}}]}
EOF
cat >"$T/leases.json" <<'EOF'
{"items":[{"metadata":{"name":"n1"},"spec":{"renewTime":"2026-11-30T12:00:05.123456Z"}}]}
EOF
ts=$(jq -n '"2026-11-30T12:00:00Z" | fromdateiso8601')
r=$(jq -s --argjson ts "$ts" --argjson want 1 -f "$ROOT/jq/nodes-ok.jq" "$T/nodes.json" "$T/leases.json")
[ "$r" = true ] && ok "nodes-ok fresh" || bad "nodes-ok fresh ($r)"
r=$(jq -s --argjson ts "$((ts + 60))" --argjson want 1 -f "$ROOT/jq/nodes-ok.jq" "$T/nodes.json" "$T/leases.json")
[ "$r" = false ] && ok "nodes-ok stale lease" || bad "nodes-ok stale lease ($r)"
jq '.items[0].spec.taints=[{"key":"node.kubernetes.io/unreachable"}]' "$T/nodes.json" >"$T/nodes-t.json"
r=$(jq -s --argjson ts "$ts" --argjson want 1 -f "$ROOT/jq/nodes-ok.jq" "$T/nodes-t.json" "$T/leases.json")
[ "$r" = false ] && ok "nodes-ok tainted" || bad "nodes-ok tainted ($r)"
r=$(jq -s --argjson ts "$ts" --argjson want 2 -f "$ROOT/jq/nodes-ok.jq" "$T/nodes.json" "$T/leases.json")
[ "$r" = false ] && ok "nodes-ok count" || bad "nodes-ok count ($r)"
# nodes-why.jq: names the Ready status, taints and lease age of each node.
r=$(jq -rs --argjson ts "$((ts + 60))" -f "$ROOT/jq/nodes-why.jq" "$T/nodes-t.json" "$T/leases.json")
[ "$r" = "n1:R=True,T=unreachable,L=-55" ] && ok "nodes-why" || bad "nodes-why ($r)"
jq '.items[0].status.conditions=[{"type":"Ready","status":"False","reason":"KubeletNotReady","message":"PLEG is not healthy: x"}]
    | .items[0].spec.taints=[{"key":"node.kubernetes.io/not-ready","effect":"NoExecute"}]' "$T/nodes.json" >"$T/nodes-f.json"
r=$(jq -rs --argjson ts "$((ts + 60))" -f "$ROOT/jq/nodes-why.jq" "$T/nodes-f.json" "$T/leases.json")
[ "$r" = "n1:R=False/KubeletNotReady/PLEG_is_not_healthy:_x,T=not-ready/NE,L=-55" ] && ok "nodes-why not ready" || bad "nodes-why not ready ($r)"
r=$(printf '' | jq -rs --argjson ts 1 -f "$ROOT/jq/nodes-why.jq")
[ "$r" = no-nodes ] && ok "nodes-why empty" || bad "nodes-why empty ($r)"

# ks-restarts.jq: sums restart counts and lists only restarted containers; a pod with no statuses is fine.
cat >"$T/pods.json" <<'EOF'
{"items":[{"metadata":{"name":"kcm-n1"},"status":{"containerStatuses":[{"name":"kcm","restartCount":2,
  "lastState":{"terminated":{"reason":"Error","finishedAt":"2026-11-30T12:00:00Z"}}}]}},
 {"metadata":{"name":"canal-x"},"status":{"containerStatuses":[{"name":"calico-node","restartCount":0,"lastState":{}},
  {"name":"kube-flannel","restartCount":1,"lastState":{}}]}},
 {"metadata":{"name":"pending"},"status":{}}]}
EOF
r=$(jq -c -f "$ROOT/jq/ks-restarts.jq" "$T/pods.json")
[ "$r" = '{"total":3,"restarted":{"kcm-n1/kcm":{"n":2,"reason":"Error","finishedAt":"2026-11-30T12:00:00Z"},"canal-x/kube-flannel":{"n":1,"reason":null,"finishedAt":null}}}' ] \
  && ok "ks-restarts" || bad "ks-restarts ($r)"
r=$(echo '{"items":[]}' | jq -c -f "$ROOT/jq/ks-restarts.jq")
[ "$r" = '{"total":0,"restarted":{}}' ] && ok "ks-restarts empty" || bad "ks-restarts empty ($r)"

# probe-answers.jq: empty inputs and a small fact set both render.
echo '{}' >"$T/empty.json"
cat >"$T/facts.json" <<'EOF'
{"P1":{"kvmUsable":true},"P3b":{"pingAtoB":true,"pingBtoA":true,"arpSingleResponder":true,"status":"ok","seconds":3},
 "P5":{"cycle1.a":{"applyRc":0,"bootIdSame":true,"readyOk":true,"dirty":"","ssh":true,"sshWaitS":1.2,"applyS":2.5,"offsetPreS":-40,"offsetPostS":0.01},
       "create.a":{"rc":0,"warnings":0,"vmStateBytes":123,"seconds":4,"listHasReady":true}}}
EOF
for f in empty facts; do
  if jq -n --slurpfile f "$T/$f.json" --slurpfile r "$T/empty.json" --slurpfile k "$T/empty.json" --slurpfile d "$T/empty.json" \
      --arg run 1 --arg sample 1 --arg sha x -f "$ROOT/jq/probe-answers.jq" >"$T/out-$f.json"; then
    ok "probe-answers $f"
  else
    bad "probe-answers $f"
  fi
done
[ "$(jq -r .decisions.labNet "$T/out-facts.json")" = macvlan ] && ok "probe decision macvlan" || bad "probe decision"
[ "$(jq -r .decisions.recipe "$T/out-facts.json")" = "A (warm, running loadvm)" ] && ok "probe decision recipe" || bad "probe recipe"

# verdict.jq: renders with no cycles (RED) and with a minimal passing cycle set.
if [ -f "$ROOT/jq/verdict.jq" ]; then
  : >"$T/cycles.jsonl"
  if jq -n --slurpfile f "$T/empty.json" --slurpfile r "$T/empty.json" --slurpfile k "$T/empty.json" --slurpfile d "$T/empty.json" \
      --slurpfile c "$T/cycles.jsonl" --arg run 1 --arg attempt 1 --arg sha x --arg label ubuntu-24.04 --argjson cfg '{}' \
      -f "$ROOT/jq/verdict.jq" >"$T/verdict.json"; then
    [ "$(jq -r .verdict "$T/verdict.json")" = RED ] && ok "verdict empty -> RED" || bad "verdict empty ($(jq -r .verdict "$T/verdict.json"))"
  else
    bad "verdict.jq"
  fi
  # With the optional host summary: host used max is derived and swap-in becomes a C6 warning.
  echo '{"samples":3,"memAvailMinMiB":7000,"swapFreeMinMiB":3000,"swapInPages":5,"swapOutPages":9}' >"$T/host.json"
  echo '{"memMiB":16000}' >"$T/runner.json"
  if jq -n --slurpfile f "$T/empty.json" --slurpfile r "$T/runner.json" --slurpfile k "$T/empty.json" --slurpfile d "$T/empty.json" \
      --slurpfile c "$T/cycles.jsonl" --slurpfile h "$T/host.json" --arg run 1 --arg attempt 1 --arg sha x --arg label ubuntu-24.04 \
      --argjson cfg '{}' -f "$ROOT/jq/verdict.jq" >"$T/verdict-h.json"; then
    r=$(jq -c '[.ram.host.usedMaxMiB, (.criteria.C6.warnings | any(. == "host swap-in 5 pages"))]' "$T/verdict-h.json")
    [ "$r" = '[9000,true]' ] && ok "verdict host summary" || bad "verdict host summary ($r)"
  else
    bad "verdict.jq with host summary"
  fi
fi
exit "$fail"
