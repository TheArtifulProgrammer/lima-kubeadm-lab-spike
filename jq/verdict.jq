# Input: null (-n). Args via --slurpfile: $f merged facts, $r runner.json, $k kvm.json, $d disk.json,
# $c cycles.jsonl, optional h (host sampler summary, read through $ARGS.named); via --arg: run,
# attempt, sha, label; via --argjson: cfg (config.json).
# Output: results.json with criteria C1-C6 and the verdict.
def frac($s): ($s // "0/0") | split("/") | map(tonumber? // 0);
def full($s): frac($s) as $x | ($x[1] > 0 and $x[0] == $x[1]);
def num: if type == "number" then . else null end;
# flannel.1's underlying device is the lab interface (iproute2 JSON names it; older versions give an ifindex).
def onlab($iface): (.vxlan_link // .vxlan_link_ifindex // "") as $l | $l == $iface or ($l != "" and $l == (.lab0_ifindex // "-"));

($f[0] // {}) as $F | ($r[0] // {}) as $R | ($k[0] // {}) as $K | ($d[0] // {}) as $D | ($c // []) as $C
| ($F.BASE // {}) as $B | ($F.UP // {}) as $U | ($F.K8S // {}) as $K8 | ($F.SNAP // {}) as $S
| ($C | map(select(.kind == "warm"))) as $W
| ($C | map(select(.kind != "warm"))) as $PC
| (($cfg.nodes // []) | map(.inst)) as $insts
| (($R.nproc // 0) >= 4) as $big
| ($cfg.labNet // "macvlan") as $net
| (if $net == "macvlan" then "lab0" else "eth0" end) as $labIface
| ((($cfg.cycles // 20) | tonumber? ) // 20) as $want
| def keyed($o; $p): [$o | to_entries[] | select(.key | startswith($p)) | .value];

  # C1: lab network, fixed MACs, static IPs, reachable
  ( (full($B.labMesh)) and (($B.macFlux // 1) == 0) and (keyed($B; "eth0MacPredictedOk.") | length > 0 and all)
    and ($C | length > 0) and all($C[]; full(.labMesh) and .macFlux == 0) ) as $c1ok
| { result: (if $c1ok then (if $net == "macvlan" then "pass" else "pass (derived MAC)" end) else "fail" end),
    evidence: "baseline mesh \($B.labMesh // "n/a"), flux \($B.macFlux // "n/a"); cycles with full mesh \([$C[] | select(full(.labMesh))] | length)/\($C | length); lab_net \($net)" } as $C1

  # C2: SSH through 127.0.0.1 forwards, back within 10 s of each apply
| ([$W[], $PC[] | .sshBackMaxS] | map(num)) as $back
| ( (keyed($U; "sshOk.") | length > 0 and all) and (($U.sshNonLoopbackListeners // 1) == 0)
    and ($back | length > 0) and all($back[]; . != null and . >= 0 and . <= 10) ) as $c2ok
| { result: (if $c2ok then "pass" else "fail" end),
    evidence: "sshAddress 127.0.0.1 + fixed ports: \(keyed($U; "sshOk.") | all); non-loopback listeners \($U.sshNonLoopbackListeners // "n/a"); SSH back max \($back | max) s over \($back | length) restores; host-to-VM routing: not available, not needed" } as $C2

  # C3: kubeadm 1.37 + Canal VXLAN across nodes
| ( ($B.nodesMain.ok // false) and (if ($cfg.opsK8s // true) then ($B.nodesOps.ok // false) else true end)
    and ((($B.vteps // {}) | [.[]] | length) == 3) and all(($B.vteps // {})[]; .localOk and .fdbOk and onlab($labIface))
    and ($B.mtu.ok // false) and full($B.curls) and (if ($cfg.opsK8s // true) then full($B.opsCurls) else true end) ) as $c3ok
| { result: (if $c3ok then "pass" else "fail" end),
    evidence: "nodes main ok \($B.nodesMain.ok // "n/a") ops ok \($B.nodesOps.ok // "n/a"); VTEPs (local IP, peers in FDB, on \($labIface)) ok \(all(($B.vteps // {})[]; .localOk and .fdbOk and onlab($labIface))); MTU \($B.mtu.ok // "n/a"); curls \($B.curls // "n/a"), ops \($B.opsCurls // "n/a")" } as $C3

  # C4: warm restores reset the lab and keep identity; identity also holds across power-on and cold cycles
| ($W | map(select(.pass)) | length) as $wpass
| ( ($W | length) == $want and $wpass == $want and all($PC[]; .identityOk and .resetOk) ) as $c4ok
| { result: (if $c4ok then "pass" else "fail" end),
    evidence: "warm cycles passing \($wpass)/\($want) (ran \($W | length)); power-on/cold identity ok \([$PC[] | select(.identityOk)] | length)/\($PC | length), reset ok \([$PC[] | select(.resetOk)] | length)/\($PC | length)" } as $C4

  # C5: warm restore to all nodes Ready in < 90 s
| ([$W[].readyS | num | select(. != null and . >= 0)] | sort) as $rs
| ([$W[] | select((.readyS // -1) >= 0 and .readyS < 90)] | length) as $u90
| ($rs | length) as $nr
| (if $nr == 0 then null else $rs[(($nr - 1) * 0.5 | floor)] end) as $p50
| (if $nr == 0 then null else $rs[(($nr - 1) * 0.95 | ceil)] end) as $p95
| ($rs | max) as $rmax
| { result: (if ($big | not) then "informational"
             elif $u90 == $want and ($W | length) == $want then "pass"
             elif $u90 >= ($want - 2) and ($rmax // 999) < 120 and $nr == ($W | length) then "amber"
             else "fail" end),
    p50: $p50, p95: $p95, max: $rmax, under90: "\($u90)/\($want)",
    misses: [$W[] | select((.readyS // -1) < 0 or .readyS >= 90) | {n, agedS, readyS, readyByCluster, lateReadyS}],
    evidence: "under 90 s \($u90)/\($want); p50 \($p50) p95 \($p95) max \($rmax) s over \($nr) Ready cycles; misses \([$W[] | select((.readyS // -1) < 0 or .readyS >= 90) | "#\(.n) (aged \(.agedS) s): ready \(.readyByCluster | tojson), late \(.lateReadyS // {} | tojson)"] | join("; ")); nproc \($R.nproc // "n/a")" } as $C5

  # C6: RAM per VM recorded at pre-snapshot, after every restore and at the end
| ( $insts | map({key: ., value: (
      ($F.RAM["preSnapshot.\(.)"] // {}) as $pre | . as $n
      | { configuredMiB: $pre.configuredMiB, guestTotalMiB: $pre.guestTotalMiB,
          usedAfterReadyMiB: ([$C[] | .ramUsedMiB[$n] | num] | max),
          availableMinMiB: ([$C[] | .ramAvailMiB[$n] | num] | min),
          qemuRssMaxMiB: ([$C[] | .qemuRssMiB[$n] | num] + [$pre.qemuRssMiB | num] | max),
          oomKills: ([$C[] | .oomKill[$n] | num] | max) } )}) | from_entries ) as $perVm
| ($ARGS.named.h[0]? // {}) as $H0
| ($H0 + (if ($H0.memAvailMinMiB | type) == "number" and ($R.memMiB | type) == "number"
           then {usedMaxMiB: ($R.memMiB - $H0.memAvailMinMiB)} else {} end)) as $H
| ( ($perVm | length) > 0 and all($perVm[]; .guestTotalMiB != null and .usedAfterReadyMiB != null) ) as $c6ok
| ([$perVm | to_entries[] | select((.value.oomKills // 0) > 0) | "OOM on \(.key)"]
   + [$perVm | to_entries[] | select(.value.availableMinMiB != null and .value.guestTotalMiB != null
       and .value.availableMinMiB < 0.15 * .value.guestTotalMiB) | "MemAvailable < 15% on \(.key)"]
   + (if ($H.swapInPages // 0) > 0 then ["host swap-in \($H.swapInPages) pages"] else [] end)) as $warn
| { result: (if $c6ok then (if ($warn | length) == 0 then "recorded" else "recorded (warnings)" end) else "missing" end),
    warnings: $warn,
    evidence: ([$perVm | to_entries[] | "\(.key) cfg \(.value.configuredMiB) used \(.value.usedAfterReadyMiB) avail-min \(.value.availableMinMiB) rss-max \(.value.qemuRssMaxMiB)"]
               + ["host avail-min \($H.memAvailMinMiB // "n/a") swap-in \($H.swapInPages // "n/a") pages"] | join("; ")) } as $C6

| ([$C1.result, $C2.result, $C3.result, $C4.result] | all(startswith("pass"))) as $c14
| (any($warn[]; startswith("OOM"))) as $oom
| {
    schema: "sl1/1",
    run: {id: $run, attempt: $attempt, sha: $sha,
          runner: {label: $label, kernel: $R.kernel, pool: $R.pool, cpu: $R.cpu, vendor: $R.vendor, nproc: $R.nproc,
                   memMiB: $R.memMiB, swapMiB: $R.swapMiB, kvm: {present: ($R.kvm.present // null), nested: $R.nested},
                   disk: {limaHome: $D.limaHome, freeGiB: $D.freeGiB, writeMBps: $D.writeMBps, readMBps: $D.readMBps}}},
    versions: {qemu: $K.qemu, packages: $K.packages, liburing: $K.liburing, kubernetes: $cfg.kubeVersion, canal: $cfg.canal,
               runtimes: ([$B.nodesMain.nodes[]?.runtime] | unique)},
    config: $cfg,
    bringUp: {startS: ($U | with_entries(select(.key | startswith("startS."))) ), nodePrepS: $K8.nodePrepS,
              initS: ($K8 | with_entries(select(.key | startswith("initS.")))), joinS: ($K8 | with_entries(select(.key | startswith("joinS.")))),
              canalReadyS: $K8.canalReadyS, images: {pullS: $K8.imagesPullS, importS: $K8.imagesImportS, tarBytes: $K8.imagesTarBytes},
              snapshots: $S},
    baseline: $B,
    cycles: $C,
    ram: {perVm: $perVm, host: $H},
    criteria: {C1: $C1, C2: $C2, C3: $C3, C4: $C4, C5: $C5, C6: $C6},
    verdict: (if $c14 and $C1.result == "pass" and $C5.result == "pass" and ($C6.result | startswith("recorded")) and ($oom | not) then "GREEN"
              elif $c14 and ($C5.result == "pass" or $C5.result == "amber" or $C5.result == "informational") then "AMBER"
              else "RED" end)
  }
