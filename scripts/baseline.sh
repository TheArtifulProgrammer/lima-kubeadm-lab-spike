#!/usr/bin/env bash
# Full run: baseline network, Kubernetes and identity checks before the ready snapshot.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# shellcheck source=checks.sh
. "$(dirname "$0")/checks.sh"
load_config
for n in "${NODES[@]}"; do cm_open "$n"; done

# ---- lab network ------------------------------------------------------------------------------
rec BASE labMesh "\"$(lab_mesh 3)\""
rec BASE macFlux "$(neigh_flux)"
rec BASE arpMaxResponders "$(arp_responders)"
livez_ok=0
for n in w1 w2 ops; do
  r=$(ssh_cm "$n" curl -sk --max-time 5 "https://${LABIP[cp]}:6443/livez" || true)
  [ "$r" = ok ] && livez_ok=$((livez_ok + 1))
done
rec BASE livezFromPeers "\"$livez_ok/3\""

# ---- nodes ------------------------------------------------------------------------------------
check_nodes() { # CLUSTER INST...
  local c=$1; shift
  local j; j=$(kc "$c" get nodes -o json)
  echo "$j" >"$OUT/nodes-$c-baseline.json"
  local want n
  want=$(for n in "$@"; do jq -cn --arg name "${NAME[$n]}" --arg ip "${LABIP[$n]}" '{name:$name, ip:$ip}'; done | jq -cs .)
  echo "$j" | jq -c --argjson want "$want" --arg kv "v$KUBE_VERSION" '
    [ $want[] as $w | (.items[] | select(.metadata.name==$w.name)) as $x
      | {name:$w.name,
         ready:([$x.status.conditions[]|select(.type=="Ready")|.status]==["True"]),
         internalIp:([$x.status.addresses[]|select(.type=="InternalIP")|.address][0]==$w.ip),
         kubelet:($x.status.nodeInfo.kubeletVersion==$kv),
         containerd2:($x.status.nodeInfo.containerRuntimeVersion|startswith("containerd://2.")),
         runtime:$x.status.nodeInfo.containerRuntimeVersion,
         flannelPublicIp:($x.metadata.annotations["flannel.alpha.coreos.com/public-ip"]==$w.ip),
         backendVxlan:($x.metadata.annotations["flannel.alpha.coreos.com/backend-type"]=="vxlan")} ]
    | {nodes:., count:length, ok:(length==($want|length) and all(.[]; .ready and .internalIp and .kubelet and .containerd2 and .flannelPublicIp and .backendVxlan))}'
}
rec BASE nodesMain "$(check_nodes cp cp w1 w2)"
[ "${OPS_K8S:-1}" = 1 ] && rec BASE nodesOps "$(check_nodes ops ops)"

# ---- VXLAN ------------------------------------------------------------------------------------
vt='{}'
for n in cp w1 w2; do
  v=$(ssh_node "$n" sudo bash -s <"$ROOT/scripts/guest/vxlan-facts.sh" | kv2json)
  # (an if, not "[ ] && echo": the loop's status feeds pipefail and would end the script)
  peers=$(for p in cp w1 w2; do if [ "$p" != "$n" ]; then echo "${LABIP[$p]}"; fi; done | sort | paste -sd, -)
  vt=$(jq -c --arg n "$n" --argjson v "$v" --arg ip "${LABIP[$n]}" --arg peers "$peers" --arg iface "$LAB_IFACE" \
    '. + {($n): ($v + {localOk:($v.vxlan_local==$ip),
       linkOk:(($v.vxlan_link // $v.vxlan_link_ifindex // "") as $l | $l == $iface or $l == ($v.lab0_ifindex // "-")),
       fdbOk:(($peers|split(",")) - ($v.fdb_dsts|split(",")) | length==0)})}' <<<"$vt")
done
rec BASE vteps "$vt"
pod_w1=$(kc cp get pod echo-w1 -o jsonpath='{.status.podIP}')
if ssh_cm cp ping -c 2 -W 1 -M "do" -s 1422 "$pod_w1" >/dev/null 2>&1; then m1=true; else m1=false; fi
if ssh_cm cp ping -c 1 -W 1 -M "do" -s 1423 "$pod_w1" >/dev/null 2>&1; then m2=false; else m2=true; fi
rec BASE mtu "$(jq -cn --argjson a "$m1" --argjson b "$m2" '{df1422:$a, df1423Refused:$b, ok:($a and $b)}')"

# ---- workloads --------------------------------------------------------------------------------
rec BASE curls "\"$(main_curls)\""
rec BASE opsCurls "\"$(ops_curls)\""

# ---- SSH, identity, RAM -----------------------------------------------------------------------
lima_json >"$OUT/lima-list-baseline.json"
for n in "${NODES[@]}"; do
  identity_json "$n" >"$OUT/identity/$n-baseline.json"
  rec BASE "eth0MacPredictedOk.$n" "$(jq '.eth0_mac==.eth0_mac_predicted' "$OUT/identity/$n-baseline.json")"
  rec BASE "canaryIgnored.$n" "$(jq '.eth0_mac!=.canary_mac' "$OUT/identity/$n-baseline.json")"
  rec RAM "preSnapshot.$n" "$(jq -c --argjson cfg "${MEM[$n]}" '{configuredMiB:$cfg, guestTotalMiB:((.mem_total_kib|tonumber)/1024|floor),
     guestAvailMiB:((.mem_avail_kib|tonumber)/1024|floor), kubepodsMiB:(((.kubepods_mem_bytes // "0")|tonumber? // 0)/1048576|floor),
     qemuRssMiB:(.qemu_rss_kib/1024|floor), qemuPssMiB:(.qemu_pss_kib/1024|floor), oomKill:(.oom_kill|tonumber? // 0)}' "$OUT/identity/$n-baseline.json")"
done
rec BASE hostRouteToLab "\"$(ip route get "${LABIP[cp]}" 2>&1 | head -1)\""
if ping -c 1 -W 1 "${LABIP[cp]}" >/dev/null 2>&1; then rec BASE hostReachesLab true; else rec BASE hostReachesLab false; fi
jq -s 'reduce .[] as $l ({}; if $l.s=="BASE" then .[$l.k]=$l.v else . end)' "$OUT/facts.jsonl" | tee "$OUT/results.d/baseline.json"
