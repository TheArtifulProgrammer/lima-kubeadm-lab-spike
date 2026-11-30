#!/usr/bin/env bash
# Full run: restore cycles. One JSON line per cycle goes to $OUT/cycles.jsonl.
#   cycles.sh warm N      running VMs: snapshot apply "ready" (loadvm), clock step, fresh-Lease wait
#   cycles.sh poweron N   stop all, start all, then apply "ready" on the running VMs
#   cycles.sh cold N      disk-only snapshot "ready-cold" applied while stopped, then a cold boot
# Criterion failures are recorded, not raised; the step fails only on infrastructure faults.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=checks.sh
. "$(dirname "$0")/checks.sh"
load_config
kind=${1:?warm|poweron|cold}
count=${2:-0}
[ "$count" -gt 0 ] 2>/dev/null || { echo "cycles $kind: 0 requested"; exit 0; }
AGED=$(jq -r '.aged // ""' "$OUT/config.json")
READY_DEADLINE=${READY_DEADLINE:-300}
declare -A NONCE
while read -r n v; do NONCE[$n]=$v; done <"$WORK/nonces"
declare -A WANT=([cp]=3 [ops]=1)
touch "$OUT/cycles.jsonl"

open_all() { local n; for n in "${NODES[@]}"; do cm_open "$n" || true; done; }
close_all() { local n; for n in "${NODES[@]}"; do cm_close "$n"; done; }

mutate() { # TAG: names the dirty objects and the dirty marker
  local i=$1 n
  open_all
  kc cp create configmap "dirty-$i" --from-literal=i="$i" >/dev/null
  kc cp create deployment "dirty-$i" --image=registry.k8s.io/e2e-test-images/agnhost:2.53 --replicas=3 -- /agnhost netexec >/dev/null
  if [ "${OPS_K8S:-1}" = 1 ]; then kc ops create configmap "dirty-$i" --from-literal=i="$i" >/dev/null; fi
  for n in "${NODES[@]}"; do ssh_cm "$n" "echo $i | sudo tee /var/lib/sl1/dirty >/dev/null; sync"; done
}

# ssh_back INST LABEL: wait for a new SSH connection; "<inst> ok|fail <secs> <epoch>" to ssh-LABEL.txt.
ssh_back() {
  local n=$1 label=$2 s st
  if s=$(wait_ssh "$n" 60); then st=ok; else st=fail; fi
  echo "$n $st $s $EPOCHREALTIME" >>"$WORK/ssh-$label.txt"
}

# apply_all TAG LABEL [ssh]: parallel snapshot apply; "<inst> <rc> <secs> <warnings> <end epoch>" per line.
# With "ssh" (VMs running), each VM's SSH-back wait starts as soon as its own apply returns, so a
# fast VM is not charged for the slowest VM's apply.
apply_all() {
  local tag=$1 label=$2 sshw=${3:-} n pids=()
  : >"$WORK/apply-$label.txt"
  for n in "${NODES[@]}"; do
    ( t=$(now); rc=0
      LIMA_TIMEOUT=300 lima snapshot apply "$n" --tag "$tag" >"$OUT/logs/apply-$label-$n.log" 2>&1 || rc=$?
      w=$(grep -cE 'level=warn(ing)?.*msg="output:' "$OUT/logs/apply-$label-$n.log" || true)
      echo "$n $rc $(since "$t") $w $EPOCHREALTIME" >>"$WORK/apply-$label.txt"
      if [ "$sshw" = ssh ]; then ssh_back "$n" "$label"; fi ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n" || true; done
}

stop_all() { local n pids=(); for n in "${NODES[@]}"; do stop_inst "$n" & pids+=($!); done; for n in "${pids[@]}"; do wait "$n"; done; }
start_all() { # LABEL [ssh]: cp first (it brings the usernet daemon up), then the rest in parallel.
  # With "ssh", each VM's SSH-back wait starts as soon as its own start returns (cold cycles).
  local label=$1 sshw=${2:-} n rc=0 pids=()
  start_inst cp "$label" || rc=1
  if [ "$sshw" = ssh ]; then ssh_back cp "$label"; fi
  for n in w1 w2 ops; do
    ( r=0; start_inst "$n" "$label" || r=1
      if [ "$sshw" = ssh ]; then ssh_back "$n" "$label"; fi
      exit "$r" ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n" || rc=1; done
  return "$rc"
}

# diag_cluster CLUSTER LABEL: cluster state and kubelet journals, written when a cluster misses Ready.
diag_cluster() {
  local c=$1 label=$2 n members
  if [ "$c" = cp ]; then members=(cp w1 w2); else members=(ops); fi
  {
    echo "== $c describe nodes"; SSH_TIMEOUT=30 kc "$c" describe nodes
    echo "== $c leases"; SSH_TIMEOUT=30 kc "$c" -n kube-node-lease get leases -o yaml
    echo "== $c pods"; SSH_TIMEOUT=30 kc "$c" get pods -A -o wide
    echo "== $c events"; SSH_TIMEOUT=30 kc "$c" get events -A --sort-by=.lastTimestamp | tail -n 100
    for n in "${members[@]}"; do
      echo "== $n date (guest UTC; host $(date -u +%FT%TZ))"; SSH_TIMEOUT=20 ssh_node "$n" date -u +%FT%T.%NZ
      echo "== $n kubelet journal"; SSH_TIMEOUT=30 ssh_node "$n" sudo journalctl -u kubelet -n 300 --no-pager
      echo "== $n crictl ps -a"; SSH_TIMEOUT=30 ssh_node "$n" sudo crictl ps -a
    done
  } >"$OUT/cycles/$label-$c-diag.txt" 2>&1 || true
}

# diag_early CLUSTER LABEL: a capture taken while a cluster is still not Ready well past the usual
# recovery time (EARLY_DIAG_S): node objects (conditions with heartbeat times, taints with
# timeAdded), the controller-manager and scheduler leader Leases, recent events, the control
# plane's controller-manager, apiserver and etcd logs, and every member's kubelet journal.
diag_early() {
  local c=$1 label=$2 n p members
  if [ "$c" = cp ]; then members=(cp w1 w2); else members=(ops); fi
  {
    echo "== $c host UTC $(date -u +%FT%T.%NZ)"
    echo "== $c nodes"; SSH_TIMEOUT=30 kc "$c" --request-timeout=10s get nodes -o yaml
    echo "== $c leader leases"; SSH_TIMEOUT=30 kc "$c" --request-timeout=10s -n kube-system get lease kube-controller-manager kube-scheduler -o yaml
    echo "== $c events"; SSH_TIMEOUT=30 kc "$c" --request-timeout=10s get events -A --sort-by=.lastTimestamp | tail -n 60
    for p in kube-controller-manager kube-apiserver etcd; do
      echo "== $c $p log (crictl, last 150 lines)"
      SSH_TIMEOUT=30 ssh_node "$c" "sudo crictl logs --timestamps --tail 150 \$(sudo crictl ps -q --name $p | head -n 1)"
    done
    for n in "${members[@]}"; do
      echo "== $n guest UTC"; SSH_TIMEOUT=20 ssh_node "$n" date -u +%FT%T.%NZ
      echo "== $n kubelet journal (last 200 entries)"; SSH_TIMEOUT=30 ssh_node "$n" sudo journalctl -u kubelet -n 200 --no-pager
    done
  } >"$OUT/cycles/$label-$c-early.txt" 2>&1 || true
}

# poll_once CLUSTER TS LOG E: one readiness poll; appends "<E> true" or "<E> false <reasons>" to LOG
# (reasons from jq/nodes-why.jq) and prints true or false.
poll_once() {
  local c=$1 ts=$2 log=$3 e=$4 out ok why
  out=$(SSH_TIMEOUT=15 ssh_cm "$c" "sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=5s get nodes -o json && sudo kubectl --kubeconfig /etc/kubernetes/admin.conf --request-timeout=5s -n kube-node-lease get leases -o json" 2>/dev/null || true)
  ok=$(jq -s --argjson ts "$ts" --argjson want "${WANT[$c]}" -f "$ROOT/jq/nodes-ok.jq" <<<"$out" 2>/dev/null || echo false)
  if [ "$ok" = true ]; then
    echo "$e true" >>"$log"
  else
    why=$(jq -rs --argjson ts "$ts" -f "$ROOT/jq/nodes-why.jq" <<<"$out" 2>/dev/null || echo no-answer)
    echo "$e false ${why:-no-answer}" >>"$log"
  fi
  echo "$ok"
}

# ready_poll CLUSTER TS T0 LABEL: first poll of a >= 20 s run of OK polls, seconds since T0 (-1 on timeout).
# If the cluster is still not OK after EARLY_DIAG_S (60 s for warm cycles, 120 s for power-on and
# cold cycles, both past their usual recovery), diag_early runs once in the background; the poll
# timing is unaffected. On timeout it dumps diagnostics, then keeps polling (not counted as Ready)
# until LATE_DEADLINE to record when, if ever, the cluster recovers: "<cluster> <first OK poll s | -1>"
# in late-LABEL.txt.
ready_poll() {
  local c=$1 ts=$2 t0=$3 label=$4 first="" e ok flaps=0 log early="" edl
  case $label in warm-*) edl=${EARLY_DIAG_S:-60} ;; *) edl=${EARLY_DIAG_S:-120} ;; esac
  log="$OUT/cycles/$label-$c.poll"
  : >"$log"
  while :; do
    e=$(since "$t0")
    if [ -z "$early" ] && [ -z "$first" ] && awk -v e="$e" -v d="$edl" 'BEGIN{exit !(e>d)}'; then
      diag_early "$c" "$label" & early=$!
    fi
    if awk -v e="$e" -v d="$READY_DEADLINE" 'BEGIN{exit !(e>d)}'; then
      echo "$c -1 $flaps" >>"$WORK/ready-$label.txt"
      diag_cluster "$c" "$label"
      while :; do
        e=$(since "$t0")
        if awk -v e="$e" -v d="${LATE_DEADLINE:-600}" 'BEGIN{exit !(e>d)}'; then
          echo "$c -1" >>"$WORK/late-$label.txt"; if [ -n "$early" ]; then wait "$early" || true; fi; return 0
        fi
        if [ "$(poll_once "$c" "$ts" "$log" "$e")" = true ]; then
          echo "$c $e" >>"$WORK/late-$label.txt"; if [ -n "$early" ]; then wait "$early" || true; fi; return 0
        fi
        sleep 2
      done
    fi
    ok=$(poll_once "$c" "$ts" "$log" "$e")
    if [ "$ok" = true ]; then
      [ -n "$first" ] || first=$e
      if awk -v e="$e" -v f="$first" 'BEGIN{exit !(e-f>=20)}'; then
        echo "$c $first $flaps" >>"$WORK/ready-$label.txt"; if [ -n "$early" ]; then wait "$early" || true; fi; return 0
      fi
    else
      [ -n "$first" ] && flaps=$((flaps + 1))
      first=""
    fi
    sleep 1
  done
}

# absent CLUSTER KIND NAME: true only when the API answers NotFound. (Not "kc ... | grep": kubectl
# exits 1 on NotFound, and pipefail would turn every match into a failure.)
absent() { local o; o=$(kc "$1" get "$2" "$3" 2>&1 || true); grep -q NotFound <<<"$o"; }

# wait_api CLUSTER CAP: until the API server answers /readyz.
wait_api() {
  local c=$1 cap=${2:-300} t
  t=$(now)
  until [ "$(SSH_TIMEOUT=10 kc "$c" get --raw /readyz 2>/dev/null)" = ok ]; do
    if awk -v s="$(since "$t")" -v c="$cap" 'BEGIN{exit !(s>c)}'; then echo "::warning::API on $c not ready after $cap s"; return 1; fi
    sleep 2
  done
}

# ks_restarts: kube-system container restarts per cluster as one JSON object,
# {cp: {total, restarted: {"pod/container": {n, reason, finishedAt}}}, ops: ...}; null for a cluster
# that does not answer. The API state is restored with every snapshot, so a total above the
# snapshot's means containers restarted during this cycle.
ks_restarts() {
  local c j out='{}'
  for c in "${CLUSTERS[@]}"; do
    j=$(SSH_TIMEOUT=30 kc "$c" -n kube-system get pods -o json 2>/dev/null | jq -c -f "$ROOT/jq/ks-restarts.jq" 2>/dev/null || true)
    [ -n "$j" ] || j=null
    out=$(jq -c --arg c "$c" --argjson j "$j" '. + {($c): $j}' <<<"$out")
  done
  echo "$out"
}

# fresh_pod TAG: a new pod scheduled onto lab-w2 and curled from echo-w1. Prints "<ok> <seconds>".
fresh_pod() {
  local i=$1 t ip got
  t=$(now)
  kc cp apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: fresh-$i
  labels: {app: fresh}
spec:
  nodeSelector: {kubernetes.io/hostname: ${NAME[w2]}}
  terminationGracePeriodSeconds: 1
  containers:
  - name: server
    image: registry.k8s.io/e2e-test-images/agnhost:2.53
    args: ["netexec", "--http-port=8080"]
    readinessProbe: {httpGet: {path: /hostname, port: 8080}, periodSeconds: 1}
EOF
  local ready=false
  if SSH_TIMEOUT=80 kc cp wait --for=condition=Ready "pod/fresh-$i" --timeout=60s >/dev/null 2>&1; then ready=true; fi
  # A slow or failed fresh pod: keep its events (sandbox, CNI, image, probe), the node's kubelet and
  # containerd journal and the node's canal pod log for the artifact.
  if [ "$ready" != true ] || awk -v s="$(since "$t")" 'BEGIN{exit !(s>10)}'; then
    {
      echo "== describe pod fresh-$i"; SSH_TIMEOUT=30 kc cp describe pod "fresh-$i"
      echo "== ${NAME[w2]} kubelet and containerd journal, last 5 min of guest time"
      SSH_TIMEOUT=30 ssh_node w2 "sudo journalctl -u kubelet -u containerd --since '5 min ago' --no-pager | tail -n 300"
      echo "== canal pod on ${NAME[w2]}, last 5 min"
      SSH_TIMEOUT=30 kc cp -n kube-system logs --all-containers --prefix --since=5m --tail=150 \
        "$(SSH_TIMEOUT=20 kc cp -n kube-system get pods -l k8s-app=canal --field-selector "spec.nodeName=${NAME[w2]}" -o name | head -n 1)"
    } >"$OUT/cycles/$i-fresh-describe.txt" 2>&1 || true
  fi
  if [ "$ready" = true ]; then
    ip=$(kc cp get pod "fresh-$i" -o jsonpath='{.status.podIP}')
    got=$(curl_hostname cp echo-w1 "http://$ip:8080/hostname")
    [ "$got" = "fresh-$i" ] && { echo "true $(since "$t")"; return 0; }
  fi
  echo "false $(since "$t")"
}

# after_restore KIND I T0 BOOT(same|changed) AGED LABEL: steps 4-11 of a cycle, then one JSON line.
# LABEL also tags the cycle's dirty objects and its fresh pod; PREV_FRESH is the previous fresh pod.
after_restore() {
  local kind=$1 i=$2 t0=$3 boot=$4 aged=$5 label=$6 n c pids=()
  # 4. SSH back. The reference is each VM's apply end, or its start end in a cold cycle (the VM
  # is stopped while a cold snapshot is applied, and limactl start returns only once SSH answers).
  awk -v l="$label" '$2==l' "$OUT/start.txt" >"$WORK/starts-$label.txt" 2>/dev/null || : >"$WORK/starts-$label.txt"
  # apply_all/start_all with "ssh" already measured each VM; fill in any VM that has no line.
  touch "$WORK/ssh-$label.txt"
  for n in "${NODES[@]}"; do
    if ! awk -v n="$n" '$1==n{f=1} END{exit !f}' "$WORK/ssh-$label.txt"; then ssh_back "$n" "$label" & pids+=($!); fi
  done
  for n in "${pids[@]}"; do wait "$n" || true; done
  open_all
  # 5. clock: offset, step (warm/poweron always; cold only if off by > 1 s), offset again
  : >"$WORK/clock-$label.txt"
  pids=()
  for n in "${NODES[@]}"; do
    # A node that cannot be reached records "x x" (no number), which fails the cycle instead of the script.
    ( pre=$(offset "$n" || echo "x x"); stepped=false
      if [ "$kind" != cold ] || awk -v o="${pre%% *}" 'BEGIN{exit !(o>1 || o<-1)}'; then
        if step_clock "$n" "$aged"; then stepped=true; else stepped=failed; fi
      fi
      post=$(offset "$n" || echo "x x")
      echo "$n $pre $post $stepped" >>"$WORK/clock-$label.txt" ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n" || true; done
  local ts
  ts=$(awk -v t="$EPOCHREALTIME" -v a="$aged" 'BEGIN{printf "%d", t+a-2}')
  # 6. recipe B: restart kubelet after the step
  if [ "$RECIPE" = B ]; then for n in "${NODES[@]}"; do ssh_cm "$n" sudo systemctl restart kubelet & done; wait; fi
  # 7. readiness on both clusters in parallel
  : >"$WORK/ready-$label.txt"
  : >"$WORK/late-$label.txt"
  pids=()
  for c in "${CLUSTERS[@]}"; do ready_poll "$c" "$ts" "$t0" "$label" & pids+=($!); done
  for c in "${pids[@]}"; do wait "$c" || true; done
  # 8. reset and identity
  local resetk8s=true idj='{}' f b rd_cm=true rd_dep=true rd_ops=true rd_prev=true rd_nonce=true resetd
  absent cp configmap "dirty-$label" || rd_cm=false
  absent cp deployment "dirty-$label" || rd_dep=false
  if [ "${OPS_K8S:-1}" = 1 ]; then absent ops configmap "dirty-$label" || rd_ops=false; fi
  if [ -n "${PREV_FRESH:-}" ]; then absent cp pod "$PREV_FRESH" || rd_prev=false; fi
  [ "$(kc cp get configmap sl1-ready -o jsonpath='{.data.nonce}' 2>/dev/null)" = "${NONCE[cp]}" ] || rd_nonce=false
  if [ "$rd_cm$rd_dep$rd_ops$rd_prev$rd_nonce" != truetruetruetruetrue ]; then resetk8s=false; fi
  resetd=$(jq -cn --argjson a "$rd_cm" --argjson b "$rd_dep" --argjson c "$rd_ops" --argjson d "$rd_prev" --argjson e "$rd_nonce" \
    '{dirtyConfigMapGone:$a, dirtyDeploymentGone:$b, opsDirtyConfigMapGone:$c, prevFreshPodGone:$d, readyNonceInApi:$e}')
  for n in "${NODES[@]}"; do
    f=$(identity_json "$n" 2>/dev/null || echo '{}')
    echo "$f" >"$OUT/identity/$n-$label.json"
    b=$(cat "$OUT/identity/$n-baseline.json")
    idj=$(jq -c --arg n "$n" --argjson f "$f" --argjson s "$(identity_same "$b" "$f" "$boot")" --arg nonce "${NONCE[$n]}" \
      '. + {($n): ($s + {ready:($f.ready==$nonce), dirtyGone:(($f.dirty // "x")==""),
            usedMiB:((($f.mem_total_kib // "0")|tonumber - (($f.mem_avail_kib // "0")|tonumber))/1024|floor),
            availMiB:((($f.mem_avail_kib // "0")|tonumber)/1024|floor), totalMiB:((($f.mem_total_kib // "0")|tonumber)/1024|floor),
            oomKill:(($f.oom_kill // "0")|tonumber? // 0), qemuRssMiB:(($f.qemu_rss_kib // 0)/1024|floor),
            qemuPssMiB:(($f.qemu_pss_kib // 0)/1024|floor), uptimeS:(($f.uptime_s // "0")|tonumber)})}' <<<"$idj")
  done
  # 9. workload
  local tw curls opsc fr mesh flux events
  tw=$(now)
  curls=$(main_curls)
  opsc=$(ops_curls)
  fr=$(fresh_pod "$label")
  PREV_FRESH="fresh-$label"
  local workload_s
  workload_s=$(since "$tw")
  mesh=$(lab_mesh 1)
  flux=$(neigh_flux)
  events=$(kc cp get events -A --field-selector reason=NodeNotReady -o json 2>/dev/null | jq '.items|length' 2>/dev/null || true)
  [ -n "$events" ] || events=-1
  if [ $((i % 5)) = 0 ]; then
    ssh_node cp sudo bash -s <"$ROOT/scripts/guest/vxlan-facts.sh" | kv2json >"$OUT/cycles/$label-vxlan-cp.json" || true
  fi
  # 10. health and resources
  local lj running aborts disks
  lj=$(lima_json)
  running=$(jq '[.[]|.status=="Running"]|all' <<<"$lj")
  aborts=$(cat "$LIMA_HOME"/*/ha.stderr.log 2>/dev/null | grep -ciE 'assertion|abort' || true)
  disks=$(for n in "${NODES[@]}"; do d=$(disk_bytes "$n" 2>/dev/null || true); jq -cn --arg n "$n" --argjson b "${d:-0}" '{($n):$b}'; done | jq -cs add)
  local ksr
  ksr=$(ks_restarts)
  # 11. one line per cycle
  jq -cn --arg kind "$kind" --argjson n "$i" --argjson aged "$aged" --arg boot "$boot" \
    --rawfile apply "$WORK/apply-$label.txt" --rawfile ssh "$WORK/ssh-$label.txt" --rawfile clock "$WORK/clock-$label.txt" \
    --rawfile ready "$WORK/ready-$label.txt" --rawfile late "$WORK/late-$label.txt" --rawfile starts "$WORK/starts-$label.txt" --argjson t0 "$t0" --argjson id "$idj" --argjson resetk8s "$resetk8s" --argjson resetd "$resetd" \
    --arg curls "$curls" --arg opsc "$opsc" --arg fresh "$fr" --argjson workloadS "$workload_s" --arg mesh "$mesh" \
    --argjson flux "$flux" --argjson events "$events" --argjson running "$running" --argjson aborts "$aborts" \
    --argjson disks "$disks" --argjson ksr "$ksr" --argjson opsk8s "${OPS_K8S:-1}" --argjson nclusters "${#CLUSTERS[@]}" --argjson nnodes "${#NODES[@]}" --argjson startS "$(cat "$WORK/start-$label.json" 2>/dev/null || echo '{}')" '
    def rows($s): $s | split("\n") | map(select(length>0) | split(" "));
    (rows($apply) | map({key:.[0], value:{rc:(.[1]|tonumber), s:(.[2]|tonumber), w:(.[3]|tonumber), end:(.[4]|tonumber)}}) | from_entries) as $ap
    | (rows($ssh) | map({key:.[0], value:{ok:(.[1]=="ok"), wait:(.[2]|tonumber), at:(.[3]|tonumber)}}) | from_entries) as $ss
    | (rows($clock) | map({key:.[0], value:{pre:(.[1]|tonumber? // null), post:(.[3]|tonumber? // null), err:(.[4]|tonumber? // null), stepped:(.[5]=="true")}}) | from_entries) as $ck
    | (rows($ready) | map({key:.[0], value:{s:(.[1]|tonumber), flaps:(.[2]|tonumber)}}) | from_entries) as $rd
    | (rows($starts) | map({key:.[0], value:(.[4]|tonumber? // null)}) | from_entries) as $se
    | ($ss | with_entries(.value = (if .value.ok
        then (.value.at - (if $kind == "cold" then ($se[.key] // $ap[.key].end // $t0) else ($ap[.key].end // $t0) end))
        else -1 end))) as $back
    | {kind:$kind, n:$n, agedS:$aged, bootExpected:$boot, startS:$startS,
       applyRc:($ap|map_values(.rc)), applyS:($ap|map_values(.s)), applyWarnings:($ap|map_values(.w)),
       applyMaxS:([$ap[].s]|max), sshOk:($ss|map_values(.ok)), sshBackS:$back,
       sshBackMaxS:(if ($ss|length) == $nnodes and ([$ss[].ok]|all) then ([$back[]]|max) else -1 end),
       sshFromT0S:($ss|map_values(.at - $t0)),
       offsetPreS:($ck|map_values(.pre)), offsetPostS:($ck|map_values(.post)), offsetErrS:($ck|map_values(.err)),
       stepped:($ck|map_values(.stepped)),
       offsetPreMinS:([$ck[].pre | numbers]|min), offsetPostMaxAbsS:(if ([$ck[].post | numbers] | length) == $nnodes then ([$ck[] | (.post - $aged) | fabs] | max) else null end),
       readyByCluster:$rd, readyS:(if ([$rd[].s]|any(. < 0)) or ($rd|length) < $nclusters then -1 else ([$rd[].s]|max) end),
       lateReadyS:(rows($late) | map({key:.[0], value:(.[1]|tonumber)}) | from_entries),
       flaps:([$rd[].flaps]|add // 0), nodeNotReadyEvents:$events, flapped:((([$rd[].flaps]|add // 0) > 0)),
       resetK8s:$resetk8s, resetDetail:$resetd, identity:$id,
       resetOk:($resetk8s and ([$id[] | .ready and .dirtyGone] | all)),
       bootIdOk:([$id[].boot] | all),
       identityOk:([$id[] | .hostname and .machineId and .hostKeys and .keyscan and .lab0 and .eth0] | all),
       curls:$curls, opsCurls:$opsc, freshOk:($fresh|split(" ")[0]=="true"), freshS:($fresh|split(" ")[1]|tonumber),
       workloadS:$workloadS, labMesh:$mesh, macFlux:$flux, allRunning:$running, abortLines:$aborts, diskBytes:$disks,
       kubeSystemRestarts:$ksr,
       ramUsedMiB:($id|map_values(.usedMiB)), ramAvailMiB:($id|map_values(.availMiB)), qemuRssMiB:($id|map_values(.qemuRssMiB)),
       oomKill:($id|map_values(.oomKill))}
    | .pass = ((.applyRc|length) == $nnodes and ([.applyRc[]]|all(.==0)) and ([.applyWarnings[]]|all(.==0)) and .resetOk and .bootIdOk and .identityOk
               and (.offsetPostMaxAbsS != null and .offsetPostMaxAbsS <= 1.0) and (.readyS >= 0) and ((.curls|split("/")) as $c | $c[0]==$c[1])
               and ((.opsCurls|split("/")) as $o | $o[0]==$o[1]) and .freshOk and ((.labMesh|split("/")) as $m | $m[0]==$m[1])
               and .macFlux==0 and .allRunning)' >>"$OUT/cycles.jsonl"
  tail -n 1 "$OUT/cycles.jsonl" | jq -c '{kind, n, applyMaxS, sshBackMaxS, offsetPreMinS, offsetPostMaxAbsS, readyS, workloadS, resetOk, bootIdOk, identityOk, curls, pass}'
}

# ------------------------------------------------------------------------------------- loops --
case $kind in
  warm)
    misses=0
    for i in $(seq 1 "$count"); do
      label="warm-$i"; aged=$(aged_for "$i")
      mutate "$label"; sleep "$DWELL"; close_all
      : >"$WORK/ssh-$label.txt"
      t0=$(now); apply_all ready "$label" ssh
      after_restore warm "$i" "$t0" same "$aged" "$label"
      if [ "$(tail -n 1 "$OUT/cycles.jsonl" | jq -r .readyS)" = -1 ]; then misses=$((misses + 1)); else misses=0; fi
      if [ "$misses" -ge 2 ]; then echo "::warning::2 consecutive warm cycles missed Ready; stopping the warm loop at $i"; rec CYC warmAbortedAt "$i"; break; fi
    done ;;
  poweron)
    for i in $(seq 1 "$count"); do
      label="poweron-$i"
      mutate "$label"; close_all; stop_all
      t0=$(now)
      start_all "$label" || echo "::warning::start failed in $label"
      for n in "${NODES[@]}"; do awk -v n="$n" -v l="$label" '$1==n && $2==l{print $3}' "$OUT/start.txt" | jq -R --arg n "$n" '{($n):(.|tonumber)}'; done | jq -cs add >"$WORK/start-$label.json"
      : >"$WORK/ssh-$label.txt"
      apply_all ready "$label" ssh
      after_restore poweron "$i" "$t0" same 0 "$label"
    done ;;
  cold)
    open_all
    kc cp delete pod -l app=fresh --ignore-not-found --wait=true >/dev/null || true
    PREV_FRESH=""
    close_all; stop_all
    for n in "${NODES[@]}"; do
      t=$(now); rc=0
      LIMA_TIMEOUT=300 lima snapshot create "$n" --tag ready-cold >"$OUT/logs/snap-create-cold-$n.log" 2>&1 || rc=$?
      rec SNAP "createCold.$n" "$(jq -cn --argjson rc "$rc" --argjson s "$(since "$t")" '{rc:$rc, seconds:$s}')"
    done
    start_all cold-setup
    for n in "${NODES[@]}"; do wait_ssh "$n" 120 >/dev/null; done
    open_all
    for c in "${CLUSTERS[@]}"; do wait_api "$c" 300; done
    for i in $(seq 1 "$count"); do
      label="cold-$i"
      mutate "$label"; close_all; stop_all
      t0=$(now)
      apply_all ready-cold "$label"
      : >"$WORK/ssh-$label.txt"
      start_all "$label" ssh || echo "::warning::start failed in $label"
      for n in "${NODES[@]}"; do awk -v n="$n" -v l="$label" '$1==n && $2==l{print $3}' "$OUT/start.txt" | jq -R --arg n "$n" '{($n):(.|tonumber)}'; done | jq -cs add >"$WORK/start-$label.json"
      after_restore cold "$i" "$t0" changed 0 "$label"
      if [ -f "$LIMA_HOME/_networks/sl1/leases.json" ]; then cp "$LIMA_HOME/_networks/sl1/leases.json" "$OUT/cycles/$label-leases.json"; fi
    done ;;
  *) echo "usage: $0 warm|poweron|cold N" >&2; exit 2 ;;
esac
close_all
