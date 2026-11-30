# shellcheck shell=bash
# shellcheck disable=SC2034  # topology arrays are used by the scripts that source this file
# Shared helpers for every harness script. Source it; do not execute it.
#
#   OUT  is uploaded as the job artifact (logs, JSON results; nothing secret).
#   WORK is never uploaded (SSH control sockets, known_hosts, kubeconfig copies, image tarballs).
set -euo pipefail
# Name the command and line when errexit ends a script, instead of a bare "exit code 1".
trap 'echo "::error file=${0##*/},line=$LINENO::command failed (rc=$?): $BASH_COMMAND" >&2' ERR

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
: "${RUNNER_TEMP:=/tmp}"
OUT=${OUT:-$RUNNER_TEMP/sl1-out}
WORK=${WORK:-$RUNNER_TEMP/sl1-work}
mkdir -p "$OUT"/{logs,cycles,identity,results.d} "$WORK/cm"
LIMA_HOME=${LIMA_HOME:-$HOME/.sl1/lima}
# Relocatable Lima prefix written by host/install-lima.sh.
LIMA_PREFIX=${LIMA_PREFIX:-$HOME/.sl1/runtime/lima/${LIMA_VERSION:-2.3.0}}
case ":$PATH:" in *":$LIMA_PREFIX/bin:"*) ;; *) PATH=$LIMA_PREFIX/bin:$PATH ;; esac
export LIMA_HOME OUT WORK PATH
GUEST_USER=sl1

# ---------------------------------------------------------------- topology ---
# The values below are inputs to the experiment, not product logic.
# NET: Lima user-v2 network per instance. LABIP/LABMAC: the macvlan "lab0" NIC.
# CANARY: a macAddress written into networks[0]; Lima 2.3.0 is expected to ignore it.
topo_probe() {
  NODES=(a b c)
  declare -gA NAME=([a]=lab-a [b]=lab-b [c]=lab-c)
  declare -gA NET=([a]=sl1 [b]=sl1 [c]=sl1c)
  declare -gA LABIP=([a]=10.10.0.21 [b]=10.10.0.22 [c]="")
  declare -gA LABMAC=([a]=52:54:00:6b:66:21 [b]=52:54:00:6b:66:22 [c]="")
  declare -gA CANARY=([a]=52:54:00:6b:67:21 [b]=52:54:00:6b:67:22 [c]=52:54:00:6b:67:23)
  declare -gA PORT=([a]=60031 [b]=60032 [c]=60033)
  declare -gA CPUS=([a]=1 [b]=1 [c]=1)
  declare -gA MEM=([a]=768 [b]=768 [c]=768)
  declare -gA DISK=([a]=8 [b]=8 [c]=8)
  LAB_HOSTS="10.10.0.21 lab-a,10.10.0.22 lab-b"
}

topo_full() {
  local profile=${1:-lite}
  NODES=(cp w1 w2 ops)
  declare -gA NAME=([cp]=lab-cp [w1]=lab-w1 [w2]=lab-w2 [ops]=lab-ops)
  declare -gA NET=([cp]=sl1 [w1]=sl1 [w2]=sl1 [ops]=sl1)
  declare -gA LABIP=([cp]=10.10.0.21 [w1]=10.10.0.22 [w2]=10.10.0.23 [ops]=10.10.0.24)
  declare -gA LABMAC=([cp]=52:54:00:6b:66:21 [w1]=52:54:00:6b:66:22 [w2]=52:54:00:6b:66:23 [ops]=52:54:00:6b:66:24)
  declare -gA CANARY=([cp]=52:54:00:6b:67:21 [w1]=52:54:00:6b:67:22 [w2]=52:54:00:6b:67:23 [ops]=52:54:00:6b:67:24)
  declare -gA PORT=([cp]=60021 [w1]=60022 [w2]=60023 [ops]=60024)
  case $profile in
    lite)
      declare -gA CPUS=([cp]=2 [w1]=2 [w2]=1 [ops]=2)
      declare -gA MEM=([cp]=1792 [w1]=1536 [w2]=1024 [ops]=1792)
      declare -gA DISK=([cp]=12 [w1]=12 [w2]=10 [ops]=12)
      OPS_K8S=1 ;;
    standard)
      declare -gA CPUS=([cp]=2 [w1]=2 [w2]=1 [ops]=2)
      declare -gA MEM=([cp]=2304 [w1]=2048 [w2]=1536 [ops]=2048)
      declare -gA DISK=([cp]=12 [w1]=12 [w2]=10 [ops]=12)
      OPS_K8S=1 ;;
    small)
      declare -gA CPUS=([cp]=2 [w1]=1 [w2]=1 [ops]=1)
      declare -gA MEM=([cp]=1536 [w1]=1280 [w2]=1024 [ops]=768)
      declare -gA DISK=([cp]=12 [w1]=12 [w2]=10 [ops]=8)
      OPS_K8S=0 ;;
    *) echo "::error::unknown profile $profile" >&2; return 2 ;;
  esac
  LAB_HOSTS="10.10.0.21 lab-cp,10.10.0.22 lab-w1,10.10.0.23 lab-w2,10.10.0.24 lab-ops"
  PROFILE=$profile
}

# ------------------------------------------------------------------ timing ---
now() { echo "$EPOCHREALTIME"; }
since() { awk -v a="$1" -v b="$EPOCHREALTIME" 'BEGIN{printf "%.3f", b-a}'; }
diff_s() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.3f", b-a}'; }

# ------------------------------------------------------------- recording ---
# rec STEP KEY VALUE  appends {s,k,v} to facts.jsonl. VALUE is kept as JSON when it parses, else as a string.
rec() {
  local s=$1 k=$2 v=${3-}
  if [ -n "$v" ] && jq -en --argjson v "$v" '$v|true' >/dev/null 2>&1; then
    jq -cn --arg s "$s" --arg k "$k" --argjson v "$v" '{s:$s,k:$k,v:$v}' >>"$OUT/facts.jsonl"
  else
    jq -cn --arg s "$s" --arg k "$k" --arg v "$v" '{s:$s,k:$k,v:$v}' >>"$OUT/facts.jsonl"
  fi
}
# recs STEP KEY VALUE always stores a string.
recs() { jq -cn --arg s "$1" --arg k "$2" --arg v "${3-}" '{s:$s,k:$k,v:$v}' >>"$OUT/facts.jsonl"; }
# kv2json: "key=value" lines on stdin -> one JSON object.
kv2json() { jq -Rn '[inputs | select(test("^[A-Za-z0-9_]+=")) | capture("^(?<key>[A-Za-z0-9_]+)=(?<value>.*)$")] | from_entries'; }

redact() { sed -E 's/(--token|--discovery-token-ca-cert-hash|--certificate-key) +[^ ]+/\1 <redacted>/g'; }

# -------------------------------------------------------------------- lima ---
# limactl with an outer timeout (PR #5854: start can hang). With NOSUDO=1 a "sudo"
# shim is first on PATH, so any sudo call by Lima is logged and fails.
lima() {
  local p=$PATH
  if [ "${NOSUDO:-0}" = 1 ]; then p="$WORK/nosudo:$PATH"; fi
  PATH=$p timeout --foreground -k 15 "${LIMA_TIMEOUT:-660}" limactl --tty=false "$@"
}
nosudo_shim() {
  mkdir -p "$WORK/nosudo"
  cat >"$WORK/nosudo/sudo" <<EOF
#!/bin/sh
echo "\$(date -u +%FT%TZ) sudo \$*" >>"$OUT/sudo-calls.log"
echo "sudo is disabled for limactl in this harness" >&2
exit 1
EOF
  chmod +x "$WORK/nosudo/sudo"
  : >>"$OUT/sudo-calls.log"
}

# Lima's eth0 MAC for an instance: 52:55:55 + sha256(host machine-id + instance dir)[0:3].
mac_for() {
  local h
  h=$(printf '%s%s' "$(tr -d '[:space:]' </etc/machine-id)" "$LIMA_HOME/$1" | sha256sum | cut -c1-6)
  echo "52:55:55:${h:0:2}:${h:2:2}:${h:4:2}"
}

lima_json() { lima list --json "$@" 2>/dev/null | jq -s .; }
inst_status() { lima list --json "$1" 2>/dev/null | jq -r '.status' | head -1; }
driver_pid() { lima list --json "$1" 2>/dev/null | jq -r '.driverPID // 0' | head -1; }

# create INST: one Lima instance from lima/node.yaml with per-node --set overrides.
# With LAB_NET other than macvlan, no lab0 is created and the lab address lives on eth0.
create_inst() {
  local n=$1 lip=${LABIP[$1]} lmac=${LABMAC[$1]}
  if [ "${LAB_NET:-macvlan}" != macvlan ]; then lip=""; lmac=""; fi
  lima create --name "$n" \
    --set ".cpus = ${CPUS[$n]}" \
    --set ".memory = \"${MEM[$n]}MiB\"" \
    --set ".disk = \"${DISK[$n]}GiB\"" \
    --set ".ssh.localPort = ${PORT[$n]}" \
    --set ".networks[0].lima = \"${NET[$n]}\"" \
    --set ".networks[0].macAddress = \"${CANARY[$n]}\"" \
    --set ".param.NODE_NAME = \"${NAME[$n]}\"" \
    --set ".param.LAB_IP = \"$lip\"" \
    --set ".param.LAB_MAC = \"$lmac\"" \
    --set ".param.LAB_HOSTS = \"${LAB_HOSTS}\"" \
    "$ROOT/lima/node.yaml"
}

# start_inst INST LABEL: start and append "<inst> <label> <seconds> <rc> <end epoch>" to start.txt.
start_inst() {
  local n=$1 label=${2:-start} t rc=0
  t=$(now)
  LIMA_TIMEOUT=${LIMA_TIMEOUT:-720} lima start --timeout 10m "$n" >"$OUT/logs/start-$n-$label.log" 2>&1 || rc=$?
  echo "$n $label $(since "$t") $rc $EPOCHREALTIME" >>"$OUT/start.txt"
  if [ "$rc" != 0 ]; then
    echo "::error::lima start $n ($label) failed rc=$rc"
    tail -n 40 "$OUT/logs/start-$n-$label.log" || true
    tail -n 40 "$LIMA_HOME/$n/ha.stderr.log" 2>/dev/null || true
  fi
  return "$rc"
}

stop_inst() {
  local n=$1 rc=0
  LIMA_TIMEOUT=300 lima stop "$n" >>"$OUT/logs/stop-$n.log" 2>&1 || rc=$?
  if [ "$rc" != 0 ]; then
    echo "::warning::graceful stop of $n failed (rc=$rc); forcing"
    LIMA_TIMEOUT=120 lima stop -f "$n" >>"$OUT/logs/stop-$n.log" 2>&1 || true
  fi
  return 0
}

# --------------------------------------------------------------------- ssh ---
# Fresh connection per call, own known_hosts with strict checking, through the 127.0.0.1 forward.
ssh_base() {
  SSH=(-F /dev/null -i "$LIMA_HOME/_config/user" -o IdentitiesOnly=yes -o BatchMode=yes -o User="$GUEST_USER"
       -o UserKnownHostsFile="$WORK/known_hosts" -o StrictHostKeyChecking=yes -o ConnectTimeout=3
       -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o LogLevel=ERROR)
}
ssh_node() {
  local n=$1; shift
  ssh_base
  timeout -k 5 "${SSH_TIMEOUT:-120}" ssh "${SSH[@]}" -o ControlMaster=no -o ControlPath=none \
    -o HostKeyAlias="sl1-$n" -p "${PORT[$n]}" 127.0.0.1 -- "$@"
}
# ControlMaster per node, opened after SSH answers and closed before any snapshot apply.
cm_open() {
  ssh -o ControlPath="$WORK/cm/$1" -O check 127.0.0.1 >/dev/null 2>&1 && return 0
  rm -f "$WORK/cm/$1"
  ssh_base
  timeout 20 ssh "${SSH[@]}" -o HostKeyAlias="sl1-$1" -p "${PORT[$1]}" -o ControlMaster=yes \
    -o ControlPath="$WORK/cm/$1" -o ControlPersist=600 -fN 127.0.0.1 >>"$OUT/logs/cm.log" 2>&1
}
ssh_cm() {
  local n=$1; shift
  ssh_base
  timeout -k 5 "${SSH_TIMEOUT:-120}" ssh "${SSH[@]}" -o HostKeyAlias="sl1-$n" -p "${PORT[$n]}" \
    -o ControlMaster=no -o ControlPath="$WORK/cm/$n" 127.0.0.1 -- "$@"
}
cm_close() { ssh -o ControlPath="$WORK/cm/$1" -O exit 127.0.0.1 >/dev/null 2>&1 || true; rm -f "$WORK/cm/$1"; }

# guest_facts INST: run scripts/guest/facts.sh in the guest, print one JSON object.
guest_facts() { ssh_node "$1" sudo bash -s <"$ROOT/scripts/guest/facts.sh" | kv2json; }

# wait_ssh INST CAP_SECONDS: poll until a new SSH connection works. Prints seconds waited.
wait_ssh() {
  local n=$1 cap=${2:-60} t
  t=$(now)
  until SSH_TIMEOUT=6 ssh_node "$n" true 2>/dev/null; do
    if awk -v s="$(since "$t")" -v c="$cap" 'BEGIN{exit !(s>c)}'; then since "$t"; return 1; fi
    sleep 0.2
  done
  since "$t"
}

# pin_hostkey INST: TOFU the ED25519 key into our known_hosts, then compare with Lima's pin.
# Prints "<our fingerprint> <lima fingerprint>".
pin_hostkey() {
  local n=$1 p=${PORT[$1]} ours limas
  touch "$WORK/known_hosts"
  ssh-keygen -R "sl1-$n" -f "$WORK/known_hosts" >/dev/null 2>&1 || true
  ssh-keyscan -T 5 -t ed25519 -p "$p" 127.0.0.1 2>/dev/null | sed "s/^\[127.0.0.1\]:$p /sl1-$n /" >>"$WORK/known_hosts"
  ours=$(grep "^sl1-$n " "$WORK/known_hosts" | ssh-keygen -lf - 2>/dev/null | awk '/ED25519/{print $2; exit}')
  limas=$(ssh-keygen -lf "$LIMA_HOME/$n/ssh.known_hosts" 2>/dev/null | awk '/ED25519/{print $2; exit}')
  echo "${ours:-none} ${limas:-none}"
}
keyscan_fp() {
  ssh-keyscan -T 5 -t ed25519 -p "${PORT[$1]}" 127.0.0.1 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk '{print $2; exit}'
}

# offset INST: guest realtime minus host midpoint, and the half-window error bar. Prints "offset err".
offset() {
  local n=$1 a b g
  a=$EPOCHREALTIME
  g=$(ssh_cm "$n" date +%s.%N 2>/dev/null || ssh_node "$n" date +%s.%N)
  b=$EPOCHREALTIME
  awk -v a="$a" -v b="$b" -v g="$g" 'BEGIN{printf "%.3f %.3f", g-(a+b)/2, (b-a)/2}'
}

# step_clock INST [AGED_SECONDS]: set guest UTC to host time (+aged) over the open ControlMaster.
step_clock() {
  local n=$1 aged=${2:-0}
  ssh_cm "$n" "sudo date -u -s @$(awk -v t="$EPOCHREALTIME" -v o="$aged" 'BEGIN{printf "%.6f", t+o}') >/dev/null"
}

qemu_rss_kib() {
  local p v=""; p=$(driver_pid "$1" || true)
  if [ "${p:-0}" -gt 0 ] 2>/dev/null; then v=$(ps -o rss= -p "$p" 2>/dev/null | tr -dc 0-9 || true); fi
  echo "${v:-0}"
}
qemu_pss_kib() {
  local p v=""; p=$(driver_pid "$1" || true)
  if [ "${p:-0}" -gt 0 ] 2>/dev/null; then v=$(awk '/^Pss:/{print $2}' "/proc/$p/smaps_rollup" 2>/dev/null || true); fi
  echo "${v:-0}"
}
vmstate_bytes() { qemu-img info -U --output=json "$LIMA_HOME/$1/disk" | jq --arg t "$2" '[.snapshots[]?|select(.name==$t)."vm-state-size"]|.[0] // 0'; }
disk_bytes() { qemu-img info -U --output=json "$LIMA_HOME/$1/disk" | jq '."actual-size" // 0'; }

summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat >>"$GITHUB_STEP_SUMMARY"; else cat; fi; }

# ------------------------------------------------------------------ full run ---
# load_config: read $OUT/config.json (written by vms-up.sh) and set the topology.
load_config() {
  local c="$OUT/config.json"
  PROFILE=$(jq -r .profile "$c"); LAB_NET=$(jq -r .labNet "$c"); RECIPE=$(jq -r .recipe "$c")
  DWELL=$(jq -r .dwell "$c"); KUBE_VERSION=$(jq -r .kubeVersion "$c"); KUBE_APT=$(jq -r .kubeApt "$c")
  CANAL=$(jq -r .canal "$c"); NET_GW=$(jq -r .netGateway "$c")
  topo_full "$PROFILE"
  if [ "$LAB_NET" = macvlan ]; then LAB_IFACE=lab0; else LAB_IFACE=eth0; fi
  if [ "${OPS_K8S:-1}" = 1 ]; then CLUSTERS=(cp ops); else CLUSTERS=(cp); fi
  MAIN=(cp w1 w2)
}
# kc CLUSTER kubectl-args...: kubectl on a control plane over its ControlMaster.
kc() { local c=$1; shift; ssh_cm "$c" sudo kubectl --kubeconfig /etc/kubernetes/admin.conf "$@"; }
# aged_for CYCLE: seconds to add to the clock step, from AGED="19:86400,20:604800".
aged_for() { tr ',' '\n' <<<"${AGED:-}" | awk -F: -v i="$1" '$1==i{print $2; f=1} END{if(!f) print 0}'; }
# par FN ARGS... over NODES in parallel; fails if any fails.
par_nodes() {
  local fn=$1 n rc=0 pids=(); shift
  for n in "${NODES[@]}"; do "$fn" "$n" "$@" & pids+=($!); done
  for n in "${pids[@]}"; do wait "$n" || rc=1; done
  return "$rc"
}
