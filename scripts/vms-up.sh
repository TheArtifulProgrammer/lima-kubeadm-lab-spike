#!/usr/bin/env bash
# Full run, bring-up: config.json, user-v2 network, 4 instances, start (cp first), host-key pinning.
# Env (from s-l1.yml): PROFILE auto|lite|standard|small, LAB_NET macvlan|eth0-alias|dhcp-pinned,
# RECIPE A|B, DWELL, AGED, KUBE_VERSION, KUBE_APT, CANAL.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

profile=${PROFILE:-auto}
if [ "$profile" = auto ]; then
  mem_gib=$(awk '/^MemTotal:/{printf "%d", $2/1048576}' /proc/meminfo)
  if [ "$(nproc)" -ge 4 ] && [ "$mem_gib" -ge 15 ]; then profile=lite; else profile=small; fi
fi
LAB_NET=${LAB_NET:-macvlan}
case $LAB_NET in
  macvlan|eth0-alias) gw=192.168.130.1/24 ;;
  dhcp-pinned) gw=10.10.0.1/24 ;;
  *) echo "::error::unknown lab_net $LAB_NET"; exit 2 ;;
esac
topo_full "$profile"
jq -n --arg profile "$profile" --arg labNet "$LAB_NET" --arg recipe "${RECIPE:-A}" --argjson dwell "${DWELL:-20}" \
  --arg aged "${AGED:-}" --arg kubeVersion "${KUBE_VERSION:-1.37.3}" --arg kubeApt "${KUBE_APT:-1.37.3-1.1}" \
  --arg canal "${CANAL:-3.32.2}" --arg netGateway "$gw" --argjson opsK8s "${OPS_K8S:-1}" \
  --argjson cycles "${CYCLES:-20}" --argjson poweron "${POWERON_CYCLES:-2}" --argjson cold "${COLD_CYCLES:-2}" \
  --argjson nodes "$(for n in "${NODES[@]}"; do jq -cn --arg inst "$n" --arg name "${NAME[$n]}" --argjson cpus "${CPUS[$n]}" \
      --argjson mem "${MEM[$n]}" --argjson disk "${DISK[$n]}" --argjson port "${PORT[$n]}" --arg ip "${LABIP[$n]}" \
      --arg mac "${LABMAC[$n]}" '{inst:$inst, name:$name, cpus:$cpus, memoryMiB:$mem, diskGiB:$disk, sshPort:$port, labIp:$ip, labMac:$mac}'; done | jq -cs .)" \
  '{profile:$profile, labNet:$labNet, recipe:$recipe, dwell:$dwell, aged:$aged, kubeVersion:$kubeVersion, kubeApt:$kubeApt,
    canal:$canal, netGateway:$netGateway, opsK8s:($opsK8s==1), cycles:$cycles, poweronCycles:$poweron,
    coldCycles:$cold, nodes:$nodes}' >"$OUT/config.json"
cat "$OUT/config.json"
load_config

lima network create sl1 --gateway "$NET_GW"
lima network list --json >"$OUT/networks.json" 2>/dev/null || true
cp "$LIMA_HOME/_config/networks.yaml" "$OUT/networks.yaml"
if [ "$LAB_NET" = dhcp-pinned ]; then
  # Design C: reserve each lab IP for the instance's predicted eth0 MAC before the daemon first starts.
  mkdir -p "$LIMA_HOME/_networks/sl1"
  for n in "${NODES[@]}"; do jq -n --arg ip "${LABIP[$n]}" --arg mac "$(mac_for "$n")" '{($ip): $mac}'; done \
    | jq -s 'add' >"$LIMA_HOME/_networks/sl1/leases.json"
  cp "$LIMA_HOME/_networks/sl1/leases.json" "$OUT/leases-seeded.json"
fi
for n in "${NODES[@]}"; do
  if ss -Hltn "sport = :${PORT[$n]}" | grep -q .; then echo "::error::port ${PORT[$n]} already in use"; exit 4; fi
  create_inst "$n"
done

# Permissions can be reset by udev after package installs; check right before the first start.
[ -r /dev/kvm ] && [ -w /dev/kvm ] || { echo "::error::/dev/kvm not rw before start ($(stat -c '%a %U:%G' /dev/kvm))"; exit 2; }
: >"$OUT/start.txt"
start_inst cp up
rc=0; pids=()
for n in w1 w2 ops; do start_inst "$n" up & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
cat "$OUT/start.txt"
lima_json >"$OUT/lima-list.json"
[ "$rc" = 0 ] || exit 1

for n in "${NODES[@]}"; do
  rec UP "startS.$n" "$(awk -v n="$n" '$1==n && $2=="up"{print $3}' "$OUT/start.txt")"
  read -r ours limas < <(pin_hostkey "$n")
  rec UP "hostKeyMatchesLimaPin.$n" "$([ "$ours" = "$limas" ] && [ "$ours" != none ] && echo true || echo false)"
  recs UP "hostKeyFp.$n" "$ours"
  rec UP "sshOk.$n" "$(jq --arg n "$n" --argjson p "${PORT[$n]}" '[.[]|select(.name==$n)|(.sshAddress=="127.0.0.1" and .sshLocalPort==$p and .status=="Running")]|all' "$OUT/lima-list.json")"
done
ss -Hltnp 2>/dev/null | grep -E ':(6002[1-4])\b' | tee "$OUT/ssh-listeners.txt" || true
rec UP sshListeners "$(grep -c . "$OUT/ssh-listeners.txt" || true)"
rec UP sshNonLoopbackListeners "$(awk '{print $4}' "$OUT/ssh-listeners.txt" | grep -vc '^127\.0\.0\.1:' || true)"

if [ "$LAB_NET" = eth0-alias ]; then
  # Design B: the lab address as a second address on eth0 through a networkd drop-in.
  for n in "${NODES[@]}"; do
    ssh_node "$n" "sudo install -d /etc/systemd/network/10-netplan-eth0.network.d && printf '[Network]\nAddress=%s/24\n' ${LABIP[$n]} | sudo tee /etc/systemd/network/10-netplan-eth0.network.d/50-lab.conf >/dev/null && sudo networkctl reload && sudo networkctl reconfigure eth0"
  done
  sleep 3
fi
for n in "${NODES[@]}"; do
  guest_facts "$n" >"$OUT/identity/$n-boot.json"
  ip=$(jq -r --arg i "$LAB_IFACE" 'if $i=="lab0" then .lab0_ip else .eth0_ip end' "$OUT/identity/$n-boot.json")
  echo "$n: $LAB_IFACE $ip"
  case ",$ip," in *",${LABIP[$n]}/24,"*) ;; *) echo "::error::$n has no ${LABIP[$n]} on $LAB_IFACE ($ip)"; exit 1 ;; esac
done
echo "vms-up: profile $PROFILE, lab_net $LAB_NET, all 4 running"
