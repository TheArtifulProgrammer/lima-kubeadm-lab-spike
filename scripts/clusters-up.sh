#!/usr/bin/env bash
# Full run: node prep on all VMs, Canal manifest and images, kubeadm init (main and ops clusters),
# joins, Canal, test workloads.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
load_config
k8s_nodes=(cp w1 w2)
[ "${OPS_K8S:-1}" = 1 ] && k8s_nodes+=(ops)

# ---- node prep (parallel) -------------------------------------------------------------------
prep() {
  SSH_TIMEOUT=1800 ssh_node "$1" sudo env KUBE_MINOR="v${KUBE_VERSION%.*}" KUBE_APT="$KUBE_APT" \
    KUBE_VERSION="$KUBE_VERSION" LAB_IP="${LABIP[$1]}" bash -s <"$ROOT/scripts/guest/node-prep.sh" \
    >"$OUT/logs/node-prep-$1.log" 2>&1
}
t=$(now); rc=0; pids=()
for n in "${k8s_nodes[@]}"; do prep "$n" & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
rec K8S nodePrepS "$(since "$t")"
if [ "$rc" != 0 ]; then
  for n in "${k8s_nodes[@]}"; do echo "== $n"; tail -n 30 "$OUT/logs/node-prep-$n.log"; done
  exit 1
fi
if [ "${OPS_K8S:-1}" != 1 ]; then
  ssh_node ops "sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 -qq update && sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 -qqy install iputils-arping netcat-openbsd >/dev/null"
fi

# ---- Canal manifest and images ----------------------------------------------------------------
curl -fsSL --retry 3 -o "$WORK/canal.yaml" "https://raw.githubusercontent.com/projectcalico/calico/v${CANAL}/manifests/canal.yaml"
sha256sum "$WORK/canal.yaml" | awk '{print $1}' >"$OUT/canal.sha256"
grep -q 'canal_iface: ""' "$WORK/canal.yaml" || { echo "::error::canal.yaml has no empty canal_iface to set"; exit 1; }
sed -i "s#canal_iface: \"\"#canal_iface: \"$LAB_IFACE\"#" "$WORK/canal.yaml"
grep -q '"Network": "10.244.0.0/16"' "$WORK/canal.yaml" || echo "::warning::canal net-conf is not 10.244.0.0/16"
bash "$ROOT/scripts/host/images.sh"

# ---- kubeadm init (cp and ops in parallel) ----------------------------------------------------
render_init() {
  sed -e "s/@IP@/${LABIP[$1]}/g" -e "s/@NAME@/${NAME[$1]}/g" -e "s/@KUBE_VERSION@/$KUBE_VERSION/g" \
    "$ROOT/k8s/kubeadm-init.yaml.tpl" >"$WORK/kubeadm-$1.yaml"
}
init_cp() {
  local c=$1 t
  t=$(now)
  ssh_cm "$c" sudo tee /root/kubeadm.yaml >/dev/null <"$WORK/kubeadm-$c.yaml"
  SSH_TIMEOUT=900 ssh_cm "$c" sudo kubeadm init --config /root/kubeadm.yaml \
    --ignore-preflight-errors=Mem,NumCPU --skip-token-print >"$OUT/logs/kubeadm-init-$c.log" 2>&1
  echo "$c $(since "$t")" >>"$WORK/init.txt"
}
: >"$WORK/init.txt"
rc=0; pids=()
for c in "${CLUSTERS[@]}"; do render_init "$c"; cm_open "$c"; init_cp "$c" & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
while read -r c s; do rec K8S "initS.$c" "$s"; done <"$WORK/init.txt"
if [ "$rc" != 0 ]; then for c in "${CLUSTERS[@]}"; do tail -n 40 "$OUT/logs/kubeadm-init-$c.log"; done; exit 1; fi

# ---- joins ------------------------------------------------------------------------------------
JOIN=$(ssh_cm cp sudo kubeadm token create --ttl 30m --print-join-command)
tok=$(grep -oE -- '--token [^ ]+' <<<"$JOIN" | cut -d' ' -f2)
echo "::add-mask::$tok"
join() {
  local t; t=$(now)
  SSH_TIMEOUT=600 ssh_node "$1" "sudo $JOIN" >"$OUT/logs/kubeadm-join-$1.log" 2>&1
  echo "$1 $(since "$t")" >>"$WORK/join.txt"
}
: >"$WORK/join.txt"
rc=0; pids=()
for n in w1 w2; do join "$n" & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
while read -r n s; do rec K8S "joinS.$n" "$s"; done <"$WORK/join.txt"
[ "$rc" = 0 ] || { for n in w1 w2; do tail -n 30 "$OUT/logs/kubeadm-join-$n.log"; done; exit 1; }

# ---- Canal ------------------------------------------------------------------------------------
if [ "$LAB_NET" = eth0-alias ]; then
  for n in cp w1 w2; do kc cp annotate node "${NAME[$n]}" --overwrite "flannel.alpha.coreos.com/node-public-ip=${LABIP[$n]}"; done
  [ "${OPS_K8S:-1}" = 1 ] && kc ops annotate node "${NAME[ops]}" --overwrite "flannel.alpha.coreos.com/node-public-ip=${LABIP[ops]}"
fi
t=$(now)
# Server-side apply: Calico's CRDs are too large for the client-side last-applied annotation.
for c in "${CLUSTERS[@]}"; do kc "$c" apply --server-side --force-conflicts -f - <"$WORK/canal.yaml" >"$OUT/logs/canal-apply-$c.log"; done
if [ "${OPS_K8S:-1}" = 1 ]; then kc ops taint nodes "${NAME[ops]}" node-role.kubernetes.io/control-plane- || true; fi
for c in "${CLUSTERS[@]}"; do
  SSH_TIMEOUT=700 kc "$c" wait --for=condition=Ready node --all --timeout=600s
  SSH_TIMEOUT=700 kc "$c" -n kube-system wait --for=condition=Ready pod --all --timeout=600s
done
rec K8S canalReadyS "$(since "$t")"

# ---- test workloads ---------------------------------------------------------------------------
render_echo() { sed -e "s/@X@/$1/g" -e "s/@NODE@/${NAME[$1]}/g" "$ROOT/k8s/echo.yaml.tpl"; }
for x in cp w1 w2; do render_echo "$x" | kc cp apply -f -; done
[ "${OPS_K8S:-1}" = 1 ] && render_echo ops | kc ops apply -f -
for c in "${CLUSTERS[@]}"; do SSH_TIMEOUT=400 kc "$c" wait --for=condition=Ready pod -l app=echo --timeout=300s; done
kc cp get nodes -o wide | tee "$OUT/logs/nodes-main.txt"
[ "${OPS_K8S:-1}" = 1 ] && kc ops get nodes -o wide | tee "$OUT/logs/nodes-ops.txt"
kc cp get pods -A -o wide >"$OUT/logs/pods-main-up.txt"
echo "clusters-up done"
