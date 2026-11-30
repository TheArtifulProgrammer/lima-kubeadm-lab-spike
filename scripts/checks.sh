# shellcheck shell=bash
# Checks shared by baseline.sh and cycles.sh. Source after lib.sh and load_config.
# Each prints a compact result on stdout and logs details under $OUT/logs.

# lab_mesh COUNT: ping every ordered pair over the lab interface. Prints "ok/total".
lab_mesh() {
  local c=${1:-1} a b ok=0 total=0
  for a in "${NODES[@]}"; do
    for b in "${NODES[@]}"; do
      [ "$a" = "$b" ] && continue
      total=$((total + 1))
      if ssh_cm "$a" ping -c "$c" -W 1 -I "$LAB_IFACE" "${LABIP[$b]}" >>"$OUT/logs/mesh.log" 2>&1; then ok=$((ok + 1)); fi
    done
  done
  echo "$ok/$total"
}

# expected_mac INST: the MAC that should answer for the instance's lab IP.
expected_mac() { if [ "$LAB_NET" = macvlan ]; then echo "${LABMAC[$1]}"; else mac_for "$1"; fi; }

# neigh_flux: neighbour entries for lab IPs that carry an unexpected MAC, over all nodes. Prints the count.
neigh_flux() {
  local a b bad=0 j
  for a in "${NODES[@]}"; do
    j=$(ssh_cm "$a" ip -j neigh show 2>/dev/null || echo '[]')
    for b in "${NODES[@]}"; do
      [ "$a" = "$b" ] && continue
      bad=$((bad + $(echo "$j" | jq --arg ip "${LABIP[$b]}" --arg m "$(expected_mac "$b")" \
        '[.[] | select(.dst==$ip and .lladdr!=null and .lladdr!=$m)] | length')))
    done
  done
  echo "$bad"
}

# arp_responders: max number of distinct MACs answering a broadcast ARP for any peer (expect 1).
arp_responders() {
  local a b n max=0
  for a in "${NODES[@]}"; do
    for b in "${NODES[@]}"; do
      [ "$a" = "$b" ] && continue
      n=$(ssh_cm "$a" sudo python3 - "$LAB_IFACE" "${LABIP[$b]}" "${LABIP[$a]}" 2 1 <"$ROOT/scripts/guest/arp-probe.py" 2>/dev/null \
        | tail -n 1 | tr ',' '\n' | grep -c . || true)
      [ "${n:-0}" -gt "$max" ] && max=$n
    done
  done
  echo "$max"
}

# curl_hostname CLUSTER SRC_POD URL: prints the body, 3 attempts.
curl_hostname() {
  local c=$1 src=$2 url=$3 i out=""
  for i in 1 2 3; do
    out=$(SSH_TIMEOUT=20 kc "$c" exec "$src" -c client -- curl -sS --max-time 5 "$url" 2>/dev/null || true)
    [ -n "$out" ] && break
    sleep 1
  done
  echo "$out"
}

# main_curls: 12 cross-node checks on the main cluster (pod IP, ClusterIP, DNS). Prints "ok/total".
main_curls() {
  local pods svcs src dst pip sip ok=0 total=0 got url
  pods=$(kc cp get pods -l app=echo -o json)
  svcs=$(kc cp get svc -o json)
  for src in w1 w2; do
    for dst in cp w1 w2; do
      [ "$src" = "$dst" ] && continue
      pip=$(echo "$pods" | jq -r --arg n "echo-$dst" '.items[]|select(.metadata.name==$n)|.status.podIP')
      sip=$(echo "$svcs" | jq -r --arg n "echo-$dst" '.items[]|select(.metadata.name==$n)|.spec.clusterIP')
      for url in "http://$pip:8080/hostname" "http://$sip/hostname" "http://echo-$dst.default.svc.cluster.local/hostname"; do
        total=$((total + 1))
        got=$(curl_hostname cp "echo-$src" "$url")
        echo "echo-$src -> $url : $got" >>"$OUT/logs/curls.log"
        [ "$got" = "echo-$dst" ] && ok=$((ok + 1))
      done
    done
  done
  echo "$ok/$total"
}

# ops_curls: pod IP and ClusterIP on the single-node ops cluster. Prints "ok/total".
ops_curls() {
  [ "${OPS_K8S:-1}" = 1 ] || { echo "0/0"; return 0; }
  local pip sip ok=0 got url
  pip=$(kc ops get pod echo-ops -o jsonpath='{.status.podIP}')
  sip=$(kc ops get svc echo-ops -o jsonpath='{.spec.clusterIP}')
  for url in "http://$pip:8080/hostname" "http://$sip/hostname"; do
    got=$(curl_hostname ops echo-ops "$url")
    echo "ops -> $url : $got" >>"$OUT/logs/curls.log"
    [ "$got" = echo-ops ] && ok=$((ok + 1))
  done
  echo "$ok/2"
}

# identity_json INST: guest facts plus host-side identity (key fingerprint, predicted MAC, QEMU memory).
identity_json() {
  local n=$1 f
  f=$(guest_facts "$n")
  jq -cn --argjson f "$f" --arg fp "$(keyscan_fp "$n")" --arg pred "$(mac_for "$n")" --arg canary "${CANARY[$n]}" \
    --argjson rss "$(qemu_rss_kib "$n")" --argjson pss "$(qemu_pss_kib "$n")" \
    '$f + {keyscan_fp:$fp, eth0_mac_predicted:$pred, canary_mac:$canary, qemu_rss_kib:$rss, qemu_pss_kib:$pss}'
}

# identity_same BASE_JSON NOW_JSON EXPECT_BOOT(same|changed): prints a JSON verdict object.
identity_same() {
  jq -cn --argjson b "$1" --argjson n "$2" --arg boot "$3" '
    {hostname:($n.hostname==$b.hostname), machineId:($n.machine_id==$b.machine_id),
     hostKeys:($n.hostkeys_sha256==$b.hostkeys_sha256), keyscan:($n.keyscan_fp==$b.keyscan_fp),
     lab0:($n.lab0_mac==$b.lab0_mac and $n.lab0_ip==$b.lab0_ip),
     eth0:($n.eth0_mac==$b.eth0_mac and $n.eth0_ip==$b.eth0_ip),
     boot:(if $boot=="same" then $n.boot_id==$b.boot_id else $n.boot_id!=$b.boot_id end)}
    | . + {ok: ([.[]] | all)}'
}
