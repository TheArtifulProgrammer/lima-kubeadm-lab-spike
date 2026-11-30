# Input: null (-n). Args: $f (merged facts), $r (runner.json), $k (kvm.json), $d (disk.json), all via --slurpfile,
# plus --arg run, sample, sha. Output: probe.json with the open-question answers of design section 16.
def b: if . == true then "yes" elif . == false then "no" elif . == null then "n/a" else tostring end;
def cyc: [ to_entries[]? | select(.key | test("^cycle[0-9]+\\.[a-z]+$")) | .value ];
def maxv(f): ([.[] | f | numbers] | max) // null;
def allv(f): (length > 0) and all(.[]; f == true);

($f[0] // {}) as $F | ($r[0] // {}) as $R | ($k[0] // {}) as $K | ($d[0] // {}) as $D
| ($F.P5 // {} | cyc) as $C
| ($F.P3b // {}) as $B | ($F.P3c // {}) as $X | ($F.P3d // {}) as $V
| ($F.P6 // {}) as $P6 | ($F.P7 // {}) as $P7 | ($F.P8 // {}) as $P8
| {
  schema: "sl1-probe/1",
  run: {id: $run, sample: $sample, sha: $sha},
  runner: $R, kvm: $K, disk: $D,
  steps: ($F | with_entries(select(.value | type == "object" and has("status"))) | map_values({status, seconds})),
  decisions: {
    labNet: (if ($B.pingAtoB == true and $B.pingBtoA == true and $B.arpSingleResponder == true) then "macvlan"
             elif ($F.P3e.pingAlias == true) then "eth0-alias"
             elif ($P7.leasePinned == true) then "dhcp-pinned"
             else "none" end),
    recipe: (if ($C | allv(.bootIdSame)) and ($C | allv(.readyOk)) and all($C[]; .dirty == "") then "A (warm, running loadvm)"
             else "cold" end)
  },
  answers: {
    OQ1: "DHCP order a=.1, b=.3: \($F.P3a.dhcpOrderAB | b); leases.json written on stop: \($P6.leasesAfterStop != null | b); same eth0 IPs after stop + reverse-order start: \($P6.dhcpSticky | b); pre-seeded leases.json pinned c to 10.10.0.23: \($P7.leasePinned | b) (usernet --leases: \($P7.usernetHasLeasesArg | b))",
    OQ2: "lab0 ping a->b \($B.pingAtoB | b), b->a \($B.pingBtoA | b); ARP responders with arp_ignore=1: [\($B.arpResponders // "")] single=\($B.arpSingleResponder | b); neighbour MAC ok: \($B.neighOk | b); TCP over lab0 HTTP \($B.tcpHttpCode // "n/a"); DF 1472: \($B.mtu1500 | b); without arp_ignore: [\($X.arpRespondersWithoutArpIgnore // "")] flux=\($X.fluxDemonstrated | b)",
    OQ3: "manual VXLAN (UDP 8472) over lab0 ping: \($V.ping | b); vxlan MTU \($V.vxpMtu // "n/a"); DF 1422 passes: \($V.mtu1422 | b); 1423 refused: \($V.mtu1423Refused | b)",
    OQ4: "savevm rc a/b: \($F.P5["create.a"].rc // "n/a")/\($F.P5["create.b"].rc // "n/a"), HMP warnings \($F.P5["create.a"].warnings // "n/a")/\($F.P5["create.b"].warnings // "n/a"), vm-state bytes \($F.P5["create.a"].vmStateBytes // "n/a")/\($F.P5["create.b"].vmStateBytes // "n/a"), create s \($F.P5["create.a"].seconds // "n/a")/\($F.P5["create.b"].seconds // "n/a"); \($C | length) restores: apply rc all 0: \($C | allv(.applyRc == 0) | b), boot_id kept: \($C | allv(.bootIdSame) | b), ready nonce kept: \($C | allv(.readyOk) | b), dirty gone: \(all($C[]; .dirty == "") and ($C | length > 0) | b), max apply \($C | maxv(.applyS)) s",
    OQ5: "new SSH after loadvm: all ok \($C | allv(.ssh) | b); wait after apply max \($C | maxv(.sshWaitS)) s; from t0 max \($C | maxv(.sshFromT0S)) s; clock offset before step min \(([$C[].offsetPreS | numbers] | min) // null) s, after step max |\(([$C[].offsetPostS | numbers | fabs] | max) // null)| s; limactl shell after loadvm rc \($F.P5.limactlShellAfterLoadvm.rc // "n/a") in \($F.P5.limactlShellAfterLoadvm.seconds // "n/a") s",
    OQ7: "power-on: start \($P6.poweronStartS // "n/a") s + apply \($P6["poweron.a"].applyS // "n/a") s, SSH \($P6["poweron.a"].sshWaitS // "n/a") s, boot_id restored \($P6["poweron.a"].bootIdSame | b), ready kept \($P6["poweron.a"].readyOk | b); RAM snapshot applied while stopped: rc \($P6.stoppedApplyRam.rc // "n/a"), boots \($P6.stoppedApplyBoot != null | b), ready kept \($P6.stoppedApplyBoot.readyOk | b), dirty \"\($P6.stoppedApplyBoot.dirty // "")\", ext4 journal replay lines \($P6.stoppedApplyBoot.journalReplayLines // "n/a"), fs error lines \($P6.stoppedApplyBoot.fsErrorLines // "n/a"), lab0 ok \($P6.stoppedApplyBoot.lab0Ok | b); after a plain restart lab0 unit \($P6["lab0UnitAfterRestart.a"] // "n/a"), lab0 ok \($P6["lab0AfterRestart.a"] | b), lab ping \($P6.labPingAfterRestart | b); stopped snapshot create \($P6.coldCreate.seconds // "n/a") s, apply \($P6.coldApply.seconds // "n/a") s, start \($P6.coldStartS // "n/a") s, reverted \($P6.coldResult.dirty == "" | b)",
    OQ9: "QEMU \($K.qemu // "n/a"); liburing linked: \($K.liburing | b); 2 GiB over lab0 with apt traffic: rc \($P8.transfer.rc // "n/a"), \($P8.transfer.MBps // "n/a") MB/s; all VMs Running after: \($P8.allRunning | b); Assertion/abort lines: \($P8.abortLines // "n/a")",
    OQ10: "product_uuid a=\($F.P4["productUuid.a"] // "n/a") b=\($F.P4["productUuid.b"] // "n/a"); same: \($F.P4.productUuidSame | b); zero/empty: \($F.P4.productUuidZeroOrEmpty | b); machine-ids distinct: \($F.P4.machineIdsDistinct | b)",
    OQ11: "usernet daemon user \($F.P2.usernetUser // "n/a") (runner user \($F.P2.runnerUser // "n/a")); sudo calls by limactl: \($F.P2.sudoCalls // "n/a"); generated networks.yaml socketVMNet path: \"\($F.P2.networksYamlSocketVMNet // "")\"",
    OQ12: "pool \($R.pool // "n/a"); / free \($D.rootFreeBeforeGiB // "n/a") -> \($D.rootFreeAfterGiB // "n/a") GiB after cleanup; /mnt free \($D.mntFreeGiB // "n/a") GiB; LIMA_HOME \($D.limaHome // "n/a"); dd write/read \($D.writeMBps // "n/a")/\($D.readMBps // "n/a") MB/s",
    OQ13: "udev rule applied after apt; /dev/kvm rw right before first VM start: \($F.P1.kvmRwBeforeStart | b) (\($F.P1.kvmModeBeforeStart // "n/a")); rw at end: \($F.P1.kvmRwAtEnd | b)",
    OQ14: "create with several --set: \($F.P2.createWithSet | b); param rendered in system provision (hostname override a/b/c): \($F.P3a["hostnameOverridden.a"] | b)/\($F.P3a["hostnameOverridden.b"] | b)/\($F.P3a["hostnameOverridden.c"] | b); list --json sshLocalPort fixed: \($F.P2["sshLocalPortOk.a"] | b); sshAddress \($F.P2["sshAddress.a"] // "n/a"); snapshot list --json has tag ready: \($F.P5["create.a"].listHasReady | b); eth0 MAC = predicted formula a/b/c: \($F.P3a["eth0MacPredictedOk.a"] | b)/\($F.P3a["eth0MacPredictedOk.b"] | b)/\($F.P3a["eth0MacPredictedOk.c"] | b); canary MAC ignored: \($F.P3a["canaryIgnored.a"] | b)",
    OQ15: "kernel \($R.kernel // "n/a") (\($R.pool // "n/a")), \($R.vendor // "n/a") \($R.cpu // ""), nproc \($R.nproc // "n/a"), RAM \($R.memMiB // "n/a") MiB, virt flags \($R.virtFlags // "n/a"), nested \($R.nested // "n/a"), KVM usable \($F.P1.kvmUsable | b)"
  },
  identity: {
    hostKeyMatchesLimaPin: [($F.P4 // {}) | to_entries[] | select(.key | startswith("hostKeyMatchesLimaPin.")) | .value] | all,
    hostKeysSameAfterRestores: ($C | allv(.hostKeysSame)),
    hostnameSameAfterRestores: ($C | allv(.hostnameSame)),
    lab0SameAfterRestores: ($C | allv(.lab0Same))
  },
  ram: ($F.RAM // {}),
  facts: $F
}
