#!/usr/bin/env bash
# Probe P2-P8 on three tiny VMs (no Kubernetes). P0/P1 ran in host/facts.sh and host/install-qemu.sh;
# P9 (probe.json, answers) is report.sh probe. Every check is recorded in $OUT/facts.jsonl as
# {s: step, k: key, v: value}; a failing check never stops the probe, a failing prerequisite skips
# the steps that need it.
#   a, b: network sl1 (192.168.130.0/24; gateway .2), lab0 10.10.0.21 / .22
#   c:    network sl1c (10.10.0.0/24; gateway .2), no lab0, DHCP lease pre-seeded to 10.10.0.23
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
topo_probe
NOSUDO=1
nosudo_shim
: >"$OUT/start.txt"
CYCLES=${PROBE_CYCLES:-3}

chk() { local s=$1 k=$2; shift 2; if "$@"; then rec "$s" "$k" true; else rec "$s" "$k" false; fi; }

# run_step ID FN: runs FN in a subshell with errexit, logs it, records status; sets STEP_RC.
# Never call it from an if/&&/|| context: bash then ignores errexit inside FN, even in a subshell.
STEP_RC=0
run_step() {
  local id=$1 fn=$2 t
  t=$(now)
  echo "::group::$id ($fn)"
  set +e
  ( set -euo pipefail; "$fn" ) 2>&1 | tee "$OUT/logs/probe-$id.log"
  STEP_RC=${PIPESTATUS[0]}
  set -e
  echo "::endgroup::"
  rec "$id" seconds "$(since "$t")"
  if [ "$STEP_RC" = 0 ]; then recs "$id" status ok; else recs "$id" status fail; echo "::warning::$id failed (rc=$STEP_RC)"; fi
}

# --------------------------------------------------------------------------------------------- P2 --
p2_lima() {
  limactl --version
  lima network create sl1 --gateway 192.168.130.1/24
  lima network create sl1c --gateway 10.10.0.1/24
  lima network list --json >"$OUT/networks.json" || lima network list >"$OUT/networks.txt"
  cp "$LIMA_HOME/_config/networks.yaml" "$OUT/networks.yaml"
  recs P2 networksYamlSocketVMNet "$(awk '$1=="socketVMNet:"{print $2}' "$OUT/networks.yaml")"
  for n in "${NODES[@]}"; do
    if ss -Hltn "sport = :${PORT[$n]}" | grep -q .; then echo "port ${PORT[$n]} busy"; return 4; fi
    create_inst "$n"
  done
  rec P2 createWithSet true
  rec P2 paramSetInLimaYaml "$(grep -q 'NODE_NAME: lab-a' "$LIMA_HOME/a/lima.yaml" && echo true || echo false)"
  cp "$LIMA_HOME/a/lima.yaml" "$OUT/lima-yaml-a.yaml"
  # P7 setup: pin c's DHCP lease before sl1c's daemon first starts.
  mkdir -p "$LIMA_HOME/_networks/sl1c"
  jq -n --arg mac "$(mac_for c)" '{"10.10.0.23": $mac}' >"$LIMA_HOME/_networks/sl1c/leases.json"
  cp "$LIMA_HOME/_networks/sl1c/leases.json" "$OUT/leases-sl1c-seeded.json"
  recs P7 seededMac "$(mac_for c)"
}

# --------------------------------------------------------------------------------------------- UP --
up() {
  # OQ13: KVM permissions right before the first VM start, after all apt installs.
  rec P1 kvmRwBeforeStart "$([ -r /dev/kvm ] && [ -w /dev/kvm ] && echo true || echo false)"
  recs P1 kvmModeBeforeStart "$(stat -c '%a %U:%G' /dev/kvm 2>/dev/null || echo missing)"
  start_inst a first
  local pb pc rc=0
  start_inst b first & pb=$!
  start_inst c first & pc=$!
  wait "$pb" || rc=1
  wait "$pc" || rc=1
  cat "$OUT/start.txt"
  lima_json >"$OUT/lima-list.json"
  jq -c '.[] | {name, status, sshAddress, sshLocalPort, driverPID, hostAgentPID}' "$OUT/lima-list.json"
  [ "$rc" = 0 ] || return 1
  for n in "${NODES[@]}"; do
    recs P2 "status.$n" "$(jq -r --arg n "$n" '.[]|select(.name==$n)|.status' "$OUT/lima-list.json")"
    recs P2 "sshAddress.$n" "$(jq -r --arg n "$n" '.[]|select(.name==$n)|.sshAddress' "$OUT/lima-list.json")"
    rec P2 "sshLocalPortOk.$n" "$(jq --arg n "$n" --argjson p "${PORT[$n]}" '[.[]|select(.name==$n)|.sshLocalPort==$p]|all' "$OUT/lima-list.json")"
    read -r ours limas < <(pin_hostkey "$n")
    recs P4 "hostKeyFp.$n" "$ours"
    rec P4 "hostKeyMatchesLimaPin.$n" "$([ "$ours" = "$limas" ] && [ "$ours" != none ] && echo true || echo false)"
  done
  ss -Hltnp 2>/dev/null | grep -E ':(6003[1-3])\b' | tee "$OUT/ssh-listeners.txt" || true
  rec P2 sshListeners "$(grep -c . "$OUT/ssh-listeners.txt" || true)"
  rec P2 sshBindsLoopbackOnly "$(awk '{print $4}' "$OUT/ssh-listeners.txt" | grep -vc '^127\.0\.0\.1:' | awk '{print ($1==0)?"true":"false"}')"
  # OQ11: everything ran as the runner user, and Lima never called sudo.
  ps -o user=,pid=,args= -C limactl | tee "$OUT/limactl-ps.txt"
  recs P2 usernetUser "$(awk '/ usernet /{print $1; exit}' "$OUT/limactl-ps.txt")"
  recs P2 runnerUser "$(id -un)"
  rec P2 sudoCalls "$(wc -l <"$OUT/sudo-calls.log")"
  # The tests need only what the cloud image ships (python3, nc, curl, ip); no guest apt.
  for n in a b; do recs UP "tools.$n" "$(ssh_node "$n" 'for t in python3 nc curl ip; do command -v $t >/dev/null && printf "%s " $t; done')"; done
  for n in "${NODES[@]}"; do guest_facts "$n" >"$OUT/identity/$n-baseline.json"; cat "$OUT/identity/$n-baseline.json"; done
}

fact() { jq -r --arg k "$2" '.[$k] // ""' "$OUT/identity/$1-baseline.json"; }

# ---------------------------------------------------------------------------------- P3 network --
p3a_eth0() {
  for n in "${NODES[@]}"; do
    local mac ip pred
    mac=$(fact "$n" eth0_mac); ip=$(fact "$n" eth0_ip); pred=$(mac_for "$n")
    recs P3a "eth0Ip.$n" "$ip"
    recs P3a "eth0Mac.$n" "$mac"
    recs P3a "eth0MacPredicted.$n" "$pred"
    rec P3a "eth0MacPredictedOk.$n" "$([ "$mac" = "$pred" ] && echo true || echo false)"
    rec P3a "canaryIgnored.$n" "$([ "$mac" != "${CANARY[$n]}" ] && echo true || echo false)"
    recs P3a "hostname.$n" "$(fact "$n" hostname)"
    rec P3a "hostnameOverridden.$n" "$([ "$(fact "$n" hostname)" = "${NAME[$n]}" ] && echo true || echo false)"
  done
  # DHCP order on sl1: a started first, so it is expected to hold .1 and b .3 (gateway is .2).
  rec P3a dhcpOrderAB "$([ "$(fact a eth0_ip)" = 192.168.130.1/24 ] && [ "$(fact b eth0_ip)" = 192.168.130.3/24 ] && echo true || echo false)"
  ssh_node a ip -4 route | tee "$OUT/logs/route-a.txt"
  recs P3a defaultGw.a "$(awk '/^default/{print $3; exit}' "$OUT/logs/route-a.txt")"
  ssh_node a resolvectl dns eth0 2>/dev/null | tee "$OUT/logs/dns-a.txt" || true
  for n in a b; do
    recs P3a "lab0Mac.$n" "$(fact "$n" lab0_mac)"
    recs P3a "lab0Ip.$n" "$(fact "$n" lab0_ip)"
    rec P3a "lab0Ok.$n" "$([ "$(fact "$n" lab0_mac)" = "${LABMAC[$n]}" ] && [ "$(fact "$n" lab0_ip)" = "${LABIP[$n]}/24" ] && echo true || echo false)"
    recs P3a "lab0Unit.$n" "$(fact "$n" lab0_unit)"
  done
}

ping_lab() { ssh_node "$1" ping -c "${3:-3}" -W 1 -I lab0 "$2"; }
# arping_macs FROM TARGET_IP: distinct MACs that answered broadcast ARP requests sent out of lab0.
arping_macs() {
  ssh_node "$1" sudo python3 - lab0 "$2" "${LABIP[$1]}" 3 1 <"$ROOT/scripts/guest/arp-probe.py" 2>&1 | tee -a "$OUT/logs/arping.txt" | tail -n 1
}

p3b_lab0() {
  chk P3b pingAtoB ping_lab a 10.10.0.22
  chk P3b pingBtoA ping_lab b 10.10.0.21
  local macs
  macs=$(arping_macs a 10.10.0.22 || true)
  recs P3b arpResponders "$macs"
  rec P3b arpSingleResponder "$([ "$macs" = "${LABMAC[b]}" ] && echo true || echo false)"
  local neigh
  neigh=$(ssh_node a ip -j neigh show 10.10.0.22)
  echo "$neigh" | tee "$OUT/logs/neigh-a.json"
  recs P3b neighMac "$(echo "$neigh" | jq -r '[.[]|select(.dev=="lab0")|.lladdr][0] // ""')"
  rec P3b neighOk "$(echo "$neigh" | jq --arg m "${LABMAC[b]}" '[.[]|select(.lladdr!=null)] | length>0 and all(.dev=="lab0" and .lladdr==$m)')"
  ssh_node b "nohup python3 -m http.server 8000 --bind 10.10.0.22 --directory /tmp >/dev/null 2>&1 </dev/null &"
  sleep 1
  recs P3b tcpHttpCode "$(ssh_node a curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://10.10.0.22:8000/ || true)"
  ssh_node b "pkill -f '[h]ttp.server 8000'" || true
  chk P3b mtu1500 ssh_node a ping -c 2 -W 1 -M "do" -s 1472 -I lab0 10.10.0.22
}

p3c_flux() {
  ssh_node b sudo sysctl -qw net.ipv4.conf.eth0.arp_ignore=0 net.ipv4.conf.lab0.arp_ignore=0 \
    net.ipv4.conf.eth0.arp_announce=0 net.ipv4.conf.lab0.arp_announce=0
  ssh_node a sudo ip neigh flush dev lab0
  local macs
  macs=$(arping_macs a 10.10.0.22 || true)
  ssh_node b sudo sysctl -qw net.ipv4.conf.eth0.arp_ignore=1 net.ipv4.conf.lab0.arp_ignore=1 \
    net.ipv4.conf.eth0.arp_announce=2 net.ipv4.conf.lab0.arp_announce=2
  ssh_node a sudo ip neigh flush dev lab0
  recs P3c arpRespondersWithoutArpIgnore "$macs"
  rec P3c fluxDemonstrated "$(echo "$macs" | tr ',' '\n' | grep -c . | awk '{print ($1>=2)?"true":"false"}')"
  local after
  after=$(arping_macs a 10.10.0.22 || true)
  recs P3c arpRespondersRestored "$after"
}

p3d_vxlan() {
  ssh_node a "sudo ip link add vxp type vxlan id 4242 dstport 8472 local 10.10.0.21 remote 10.10.0.22 dev lab0 && sudo ip addr add 172.31.42.1/30 dev vxp && sudo ip link set vxp up"
  ssh_node b "sudo ip link add vxp type vxlan id 4242 dstport 8472 local 10.10.0.22 remote 10.10.0.21 dev lab0 && sudo ip addr add 172.31.42.2/30 dev vxp && sudo ip link set vxp up"
  rec P3d vxpMtu "$(ssh_node a ip -j link show vxp | jq '.[0].mtu')"
  chk P3d ping ssh_node a ping -c 3 -W 1 172.31.42.2
  chk P3d mtu1422 ssh_node a ping -c 2 -W 1 -M "do" -s 1422 172.31.42.2
  if ssh_node a ping -c 1 -W 1 -M "do" -s 1423 172.31.42.2; then rec P3d mtu1423Refused false; else rec P3d mtu1423Refused true; fi
  ssh_node a sudo ip link del vxp || true
  ssh_node b sudo ip link del vxp || true
}

p3e_alias() {
  ssh_node a sudo ip addr add 10.10.1.21/24 dev eth0
  ssh_node b sudo ip addr add 10.10.1.22/24 dev eth0
  chk P3e pingAlias ssh_node a ping -c 3 -W 1 10.10.1.22
  ssh_node a sudo ip addr del 10.10.1.21/24 dev eth0 || true
  ssh_node b sudo ip addr del 10.10.1.22/24 dev eth0 || true
}

p3f_host_route() {
  recs P3f hostRouteGet "$(ip route get 10.10.0.21 2>&1 | head -1)"
  if ping -c 1 -W 1 10.10.0.21 >/dev/null 2>&1; then rec P3f hostReachesLab true; else rec P3f hostReachesLab false; fi
}

p3g_host_loopback() {
  mkdir -p "$WORK/www"
  echo ok >"$WORK/www/index.html"
  python3 -m http.server 18080 --bind 127.0.0.1 --directory "$WORK/www" >/dev/null 2>&1 &
  local pid=$!
  sleep 1
  recs P3g guestToHostLoopbackHttp "$(ssh_node a curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://192.168.130.2:18080/ || true)"
  recs P3g guestToHostLimaInternal "$(ssh_node a curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://host.lima.internal:18080/ || true)"
  kill "$pid" 2>/dev/null || true
}

# ---------------------------------------------------------------------------------- P4 identity --
p4_identity() {
  for n in "${NODES[@]}"; do
    recs P4 "machineId.$n" "$(fact "$n" machine_id)"
    recs P4 "productUuid.$n" "$(fact "$n" product_uuid)"
    recs P4 "productUuidFile.$n" "$(fact "$n" product_uuid_file)"
    recs P4 "hostKeysSha.$n" "$(fact "$n" hostkeys_sha256)"
  done
  rec P4 machineIdsDistinct "$([ "$(fact a machine_id)" != "$(fact b machine_id)" ] && echo true || echo false)"
  rec P4 productUuidSame "$([ "$(fact a product_uuid)" = "$(fact b product_uuid)" ] && echo true || echo false)"
  rec P4 productUuidZeroOrEmpty "$(case "$(fact a product_uuid)" in ''|00000000-0000-0000-0000-000000000000) echo true ;; *) echo false ;; esac)"
  ssh_node a "cat /etc/cloud/cloud.cfg.d/99-sl1.cfg; ls /etc/cloud/cloud.cfg.d/" | tee "$OUT/logs/cloudcfg-a.txt"
}

# --------------------------------------------------------------------------------- P5 snapshots --
apply_par() { # apply_par TAG LABEL INST...: parallel apply; writes "<inst> <rc> <secs> <warnings>" lines
  local tag=$1 label=$2; shift 2
  local n pids=()
  for n in "$@"; do
    ( t=$(now); rc=0
      LIMA_TIMEOUT=300 lima snapshot apply "$n" --tag "$tag" >"$OUT/logs/snap-apply-$n-$label.log" 2>&1 || rc=$?
      w=$(grep -cE 'level=warn(ing)?.*msg="output:' "$OUT/logs/snap-apply-$n-$label.log" || true)
      echo "$n $rc $(since "$t") $w" >>"$WORK/apply-$label.txt" ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n"; done
}

# after_restore LABEL STEP T0 INST...: SSH back, clock pre/post step, identity and marker checks.
after_restore() {
  local label=$1 step=$2 t0=$3; shift 3
  local n pids=()
  for n in "$@"; do
    ( if s=$(wait_ssh "$n" 60); then echo "$n ok $s $(diff_s "$t0" "$EPOCHREALTIME")"; else echo "$n fail $s -1"; fi >>"$WORK/ssh-$label.txt" ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n"; done
  for n in "$@"; do
    local line rc secs warn sshst sshs sshT0 pre post f
    line=$(awk -v n="$n" '$1==n' "$WORK/apply-$label.txt" 2>/dev/null || true)
    read -r _ rc secs warn <<<"${line:-$n -1 -1 -1}"
    read -r _ sshst sshs sshT0 <<<"$(awk -v n="$n" '$1==n' "$WORK/ssh-$label.txt")"
    if [ "$sshst" != ok ]; then
      rec "$step" "$label.$n" "$(jq -cn --argjson rc "$rc" --argjson s "$secs" --argjson w "$warn" '{applyRc:$rc, applyS:$s, warnings:$w, ssh:false}')"
      continue
    fi
    cm_open "$n" || true
    pre=$(offset "$n" || echo "null null")
    step_clock "$n" 0 || echo "::warning::clock step failed on $n"
    post=$(offset "$n" || echo "null null")
    f=$(guest_facts "$n")
    cm_close "$n"
    echo "$f" >"$OUT/identity/$n-$label.json"
    rec "$step" "$label.$n" "$(jq -cn --argjson f "$f" --slurpfile b "$OUT/identity/$n-presnap.json" \
      --argjson rc "$rc" --argjson s "$secs" --argjson w "$warn" --argjson ss "$sshs" --argjson st0 "$sshT0" \
      --arg pre "$pre" --arg post "$post" --arg nonce "$(cat "$WORK/nonce.$n")" \
      '{applyRc:$rc, applyS:$s, warnings:$w, ssh:true, sshWaitS:$ss, sshFromT0S:$st0,
        offsetPreS:($pre|split(" ")[0]|tonumber? // null), offsetPostS:($post|split(" ")[0]|tonumber? // null),
        offsetErrS:($post|split(" ")[1]|tonumber? // null),
        bootIdSame:($f.boot_id==$b[0].boot_id), readyOk:($f.ready==$nonce), dirty:$f.dirty,
        hostnameSame:($f.hostname==$b[0].hostname), machineIdSame:($f.machine_id==$b[0].machine_id),
        hostKeysSame:($f.hostkeys_sha256==$b[0].hostkeys_sha256), eth0IpSame:($f.eth0_ip==$b[0].eth0_ip),
        eth0MacSame:($f.eth0_mac==$b[0].eth0_mac), lab0Same:($f.lab0_mac==$b[0].lab0_mac and $f.lab0_ip==$b[0].lab0_ip),
        uptimeS:($f.uptime_s|tonumber)}')"
  done
}

p5_snapshots() {
  local n pids=()
  for n in a b; do
    cat /proc/sys/kernel/random/uuid >"$WORK/nonce.$n"
    ssh_node "$n" "echo $(cat "$WORK/nonce.$n") | sudo tee /var/lib/sl1/ready >/dev/null; sudo rm -f /var/lib/sl1/dirty; sync"
    guest_facts "$n" >"$OUT/identity/$n-presnap.json"
  done
  for n in a b; do
    ( t=$(now); rc=0
      LIMA_TIMEOUT=600 lima snapshot create "$n" --tag ready >"$OUT/logs/snap-create-$n.log" 2>&1 || rc=$?
      echo "$n $rc $(since "$t")" >>"$WORK/snap-create.txt" ) & pids+=($!)
  done
  for n in "${pids[@]}"; do wait "$n"; done
  cat "$WORK/snap-create.txt"
  for n in a b; do
    local rc secs warn list vms
    read -r _ rc secs <<<"$(awk -v n="$n" '$1==n' "$WORK/snap-create.txt")"
    warn=$(grep -cE 'level=warn(ing)?.*msg="output:' "$OUT/logs/snap-create-$n.log" || true)
    list=$(lima snapshot list "$n" --json 2>/dev/null | jq -cs . || echo '[]')
    vms=$(vmstate_bytes "$n" ready)
    rec P5 "create.$n" "$(jq -cn --argjson rc "$rc" --argjson s "$secs" --argjson w "$warn" --argjson l "$list" \
      --argjson v "$vms" --argjson d "$(disk_bytes "$n")" \
      '{rc:$rc, seconds:$s, warnings:$w, list:$l, listHasReady:($l|any(.tag=="ready")), vmStateBytes:$v, diskBytes:$d}')"
  done
  local i t0
  for i in $(seq 1 "$CYCLES"); do
    for n in a b; do ssh_node "$n" "echo $i | sudo tee /var/lib/sl1/dirty >/dev/null; sync"; done
    sleep 5
    t0=$(now)
    apply_par ready "cycle$i" a b
    after_restore "cycle$i" P5 "$t0" a b
    chk P5 "cycle$i.labPing" ping_lab a 10.10.0.22 2
  done
  # #5862: Lima's own ControlMaster after loadvm.
  local t rc=0
  t=$(now)
  NOSUDO=1 LIMA_TIMEOUT=20 lima shell a true >"$OUT/logs/limactl-shell-after-loadvm.log" 2>&1 || rc=$?
  rec P5 limactlShellAfterLoadvm "$(jq -cn --argjson rc "$rc" --argjson s "$(since "$t")" '{rc:$rc, seconds:$s}')"
}

# ------------------------------------------------------------------------------ P6 power paths --
p6_power() {
  local n ipa ipb pids=()
  ipa=$(fact a eth0_ip); ipb=$(fact b eth0_ip)
  for n in a b; do ( stop_inst "$n" ) & pids+=($!); done
  for n in "${pids[@]}"; do wait "$n"; done
  if [ -f "$LIMA_HOME/_networks/sl1/leases.json" ]; then
    cp "$LIMA_HOME/_networks/sl1/leases.json" "$OUT/leases-sl1-after-stop.json"
    rec P6 leasesAfterStop "$(jq -c . "$OUT/leases-sl1-after-stop.json")"
  else
    rec P6 leasesAfterStop null
  fi
  start_inst b reverse
  start_inst a reverse
  local fa fb
  fa=$(guest_facts a); fb=$(guest_facts b)
  recs P6 eth0IpAfterReverseStart.a "$(echo "$fa" | jq -r .eth0_ip)"
  recs P6 eth0IpAfterReverseStart.b "$(echo "$fb" | jq -r .eth0_ip)"
  rec P6 dhcpSticky "$([ "$(echo "$fa" | jq -r .eth0_ip)" = "$ipa" ] && [ "$(echo "$fb" | jq -r .eth0_ip)" = "$ipb" ] && echo true || echo false)"
  rec P6 hostKeyAfterRestart.a "$([ "$(keyscan_fp a)" = "$(grep '^sl1-a ' "$WORK/known_hosts" | ssh-keygen -lf - | awk '{print $2}')" ] && echo true || echo false)"
  rec P6 bootIdChangedAfterRestart.a "$([ "$(echo "$fa" | jq -r .boot_id)" != "$(jq -r .boot_id "$OUT/identity/a-presnap.json")" ] && echo true || echo false)"
  rec P6 hostnameAfterRestart.a "$([ "$(echo "$fa" | jq -r .hostname)" = "${NAME[a]}" ] && echo true || echo false)"
  recs P6 lab0UnitAfterRestart.a "$(echo "$fa" | jq -r .lab0_unit)"
  rec P6 lab0AfterRestart.a "$(echo "$fa" | jq --arg m "${LABMAC[a]}" --arg i "${LABIP[a]}/24" '.lab0_mac==$m and .lab0_ip==$i')"
  chk P6 labPingAfterRestart ping_lab a 10.10.0.22 2

  # Power-on path: freshly booted VM, then loadvm of the running snapshot.
  local t0
  t0=$(now)
  apply_par ready poweron a
  after_restore poweron P6 "$t0" a
  rec P6 poweronStartS "$(awk '$1=="a" && $2=="reverse"{print $3}' "$OUT/start.txt" | tail -1)"

  # A RAM snapshot applied while stopped (qemu-img snapshot -a: disk only), then a cold boot.
  ssh_node a "echo stopped-apply | sudo tee /var/lib/sl1/dirty >/dev/null; sync"
  stop_inst a
  local t rc=0
  t=$(now)
  LIMA_TIMEOUT=300 lima snapshot apply a --tag ready >"$OUT/logs/snap-apply-a-stopped.log" 2>&1 || rc=$?
  rec P6 stoppedApplyRam "$(jq -cn --argjson rc "$rc" --argjson s "$(since "$t")" '{rc:$rc, seconds:$s}')"
  start_inst a after-stopped-apply || true
  cp "$LIMA_HOME/a/serial.log" "$OUT/logs/serial-a-after-stopped-apply.log" 2>/dev/null || true
  local f ser
  ser=$(grep -ciE 'EXT4-fs .*(recovery complete|recovery required)' "$OUT/logs/serial-a-after-stopped-apply.log" 2>/dev/null || true)
  f=$(guest_facts a)
  ssh_node a "sudo journalctl -k -b --no-pager | grep -iE 'EXT4-fs|I/O error|orphan' || true" >"$OUT/logs/fs-a-after-stopped-apply.txt"
  rec P6 stoppedApplyBoot "$(jq -cn --argjson f "$f" --slurpfile b "$OUT/identity/a-presnap.json" --arg nonce "$(cat "$WORK/nonce.a")" \
    --argjson fsMsgs "$(grep -ciE 'EXT4-fs .*(recovery complete|recovery required)' "$OUT/logs/fs-a-after-stopped-apply.txt" || true)" \
    --argjson fsErr "$(grep -ciE 'EXT4-fs error|I/O error' "$OUT/logs/fs-a-after-stopped-apply.txt" || true)" \
    --argjson ser "${ser:-0}" \
    '{bootIdChanged:($f.boot_id!=$b[0].boot_id), readyOk:($f.ready==$nonce), dirty:$f.dirty, hostnameSame:($f.hostname==$b[0].hostname),
      hostKeysSame:($f.hostkeys_sha256==$b[0].hostkeys_sha256), journalReplayLines:$fsMsgs, journalReplayLinesSerial:$ser,
      fsErrorLines:$fsErr, lab0Ok:($f.lab0_mac==$b[0].lab0_mac and $f.lab0_ip==$b[0].lab0_ip), lab0Unit:$f.lab0_unit}')"
  rec P6 startAfterStoppedApplyS "$(awk '$1=="a" && $2=="after-stopped-apply"{print $3}' "$OUT/start.txt" | tail -1)"

  # A snapshot created and applied while stopped.
  stop_inst a
  t=$(now); rc=0
  LIMA_TIMEOUT=300 lima snapshot create a --tag cold >"$OUT/logs/snap-create-a-cold.log" 2>&1 || rc=$?
  rec P6 coldCreate "$(jq -cn --argjson rc "$rc" --argjson s "$(since "$t")" '{rc:$rc, seconds:$s}')"
  start_inst a cold-1
  ssh_node a "echo cold | sudo tee /var/lib/sl1/dirty >/dev/null; sync"
  stop_inst a
  t=$(now); rc=0
  LIMA_TIMEOUT=300 lima snapshot apply a --tag cold >"$OUT/logs/snap-apply-a-cold.log" 2>&1 || rc=$?
  rec P6 coldApply "$(jq -cn --argjson rc "$rc" --argjson s "$(since "$t")" '{rc:$rc, seconds:$s}')"
  start_inst a cold-2
  f=$(guest_facts a)
  rec P6 coldResult "$(jq -cn --argjson f "$f" '{dirty:$f.dirty, hostname:$f.hostname, eth0Ip:$f.eth0_ip}')"
  rec P6 coldStartS "$(awk '$1=="a" && $2=="cold-2"{print $3}' "$OUT/start.txt" | tail -1)"
  lima snapshot list a --json | jq -cs . >"$OUT/snapshots-a.json" || true
}

# ------------------------------------------------------------------------------- P7 design C --
p7_leases() {
  local ip
  ip=$(fact c eth0_ip)
  recs P7 eth0Ip "$ip"
  rec P7 leasePinned "$([ "$ip" = 10.10.0.23/24 ] && echo true || echo false)"
  rec P7 usernetHasLeasesArg "$(ps -o args= -C limactl | grep -E ' usernet ' | grep -q -- '--leases 10.10.0.23=' && echo true || echo false)"
  recs P7 c.defaultGw "$(ssh_node c ip -4 route | awk '/^default/{print $3; exit}')"
}

# ------------------------------------------------------------------------- P8 traffic / #5722 --
p8_traffic() {
  ssh_node b "nohup sh -c 'nc -l 10.10.0.22 5001 >/dev/null' >/dev/null 2>&1 </dev/null &"
  local n
  for n in a b; do ssh_node "$n" "sudo nohup sh -c 'apt-get -o DPkg::Lock::Timeout=60 update >/tmp/apt-p8.log 2>&1' >/dev/null 2>&1 </dev/null &"; done
  sleep 1
  local t rc=0 s
  t=$(now)
  SSH_TIMEOUT=600 ssh_node a "head -c 2147483648 /dev/zero | nc -N -w 15 10.10.0.22 5001" || rc=$?
  s=$(since "$t")
  rec P8 transfer "$(jq -cn --argjson rc "$rc" --argjson s "$s" '{rc:$rc, seconds:$s, MBps:(if $s>0 then (2048/$s*100|round/100) else null end)}')"
  sleep 3
  lima_json >"$OUT/lima-list-after-p8.json"
  rec P8 allRunning "$(jq '[.[]|.status=="Running"]|all' "$OUT/lima-list-after-p8.json")"
  rec P8 abortLines "$(cat "$LIMA_HOME"/*/ha.stderr.log 2>/dev/null | grep -ciE 'assertion|abort' || true)"
}

ram() {
  for n in "${NODES[@]}"; do
    local f
    f=$(guest_facts "$n" || echo '{}')
    rec RAM "$n" "$(jq -cn --argjson f "$f" --argjson rss "$(qemu_rss_kib "$n")" --argjson pss "$(qemu_pss_kib "$n")" \
      --argjson cfg "${MEM[$n]}" \
      '{configuredMiB:$cfg, guestTotalMiB:(($f.mem_total_kib // "0")|tonumber/1024|floor), guestAvailMiB:(($f.mem_avail_kib // "0")|tonumber/1024|floor),
        qemuRssMiB:($rss/1024|floor), qemuPssMiB:($pss/1024|floor)}')"
  done
  rec P1 kvmRwAtEnd "$([ -r /dev/kvm ] && [ -w /dev/kvm ] && echo true || echo false)"
}

# ------------------------------------------------------------------------------------- main --
if [ "$(jq -r '.kvm.qmpEnabled' "$OUT/kvm.json" 2>/dev/null)" != true ]; then
  echo "::error::KVM not usable on this runner; the probe records facts only (no VMs under TCG)"
  rec P1 kvmUsable false
  run_step P2 p2_lima
  exit 0
fi
rec P1 kvmUsable true

run_step P2 p2_lima
if [ "$STEP_RC" != 0 ]; then echo "::error::P2 failed; no VMs"; exit 0; fi
run_step UP up
if [ "$STEP_RC" != 0 ]; then echo "::error::VM bring-up failed"; exit 0; fi
for s in "P3a p3a_eth0" "P3b p3b_lab0" "P3c p3c_flux" "P3d p3d_vxlan" "P3e p3e_alias" \
         "P3f p3f_host_route" "P3g p3g_host_loopback" "P4 p4_identity" "P7 p7_leases" \
         "P5 p5_snapshots" "P6 p6_power" "P8 p8_traffic" "RAM ram"; do
  # shellcheck disable=SC2086
  run_step $s
done
exit 0
