# lima-kubeadm-lab-spike

An experiment that answers one question: can a four-VM kubeadm lab run under
[Lima](https://github.com/lima-vm/lima) (QEMU/KVM, `user-v2` networking) on a
GitHub-hosted Linux runner, and can it be reset quickly and repeatedly from RAM snapshots?

It is plain bash, jq and one Lima template. It installs its own minimal stack in the VMs:
Ubuntu 24.04 cloud image, containerd 2.x from Ubuntu, kubeadm/kubelet/kubectl 1.37 from
pkgs.k8s.io, and the upstream Calico `canal.yaml` (flannel VXLAN).

## What it checks

| ID | Criterion | Passes when |
|---|---|---|
| C1 | 4 VMs on one `user-v2` network, each with a fixed MAC and a static `10.10.0.2x` address, reachable VM to VM | every VM's `lab0` has its configured MAC and IP; all 12 pairs ping at baseline and after every restore; neighbour tables never show another MAC for a lab IP |
| C2 | SSH only through `127.0.0.1` forwards | each VM listens on its fixed loopback port; a new SSH connection works within 10 s of each restore |
| C3 | kubeadm 1.37 with Canal VXLAN across nodes | all nodes Ready on v1.37.3 with containerd 2.x; flannel uses the lab address; pod-IP, ClusterIP and DNS checks pass across nodes |
| C4 | 20 snapshot restores with the guest clock stepped each time; host keys and hostname unchanged | every restore resets the lab (markers, objects), keeps boot_id (RAM restore), host keys, hostname, machine-id and MACs |
| C5 | restore to all nodes Ready in under 90 s | `t_ready` < 90 s in 20/20 warm cycles on a 4-vCPU runner |
| C6 | RAM per VM recorded | guest and QEMU memory recorded at three points, with OOM and swap warnings |

The verdict is GREEN when C1-C4 pass, C5 passes on a 4-vCPU runner and C6 is recorded without
OOM kills; AMBER when only C5 misses narrowly, a fallback network design was needed, or the
runner had 2 vCPUs; RED otherwise.

## Design in one screen

- Each VM's first NIC (`eth0`) is Lima's `user-v2` NIC on a management subnet
  (`192.168.130.0/24`). It carries DHCP, NAT to the internet and the SSH forward on
  `127.0.0.1:<fixed port>`. Lima 2.3.0 derives its MAC from the host and ignores
  `macAddress` on this NIC, and it has no static-IP option.
- The lab network is a macvlan `lab0` on top of `eth0`, created by a per-boot systemd unit
  inside each guest, with the fixed MAC `52:54:00:6b:66:2N` and the static address
  `10.10.0.2N/24`. The `user-v2` switch is a userspace L2 switch, so `lab0` frames travel
  VM to VM like any other station's. kubelet, kubeadm and flannel all use `lab0`.
- Reset is `limactl snapshot apply` on the running VMs (QEMU `loadvm`, RAM and disk),
  then each guest clock is stepped to host time over SSH, then the harness waits for fresh
  node Lease renewals. Success is judged by in-guest markers and boot_id, never by exit
  codes alone (Lima 2.3.0 logs QEMU monitor errors as warnings and exits 0).

## What a run does to the runner

The workflows refuse to run anywhere except a GitHub-hosted runner (`RUNNER_ENVIRONMENT`
must be `github-hosted`). On that throwaway VM they:

- if `/` has less free space than the run needs, delete preinstalled toolchains the lab does not use (`/usr/local/lib/android`,
  `/usr/share/dotnet`, `/opt/ghc`, `/usr/local/.ghcup`, `/opt/hostedtoolcache/CodeQL`,
  `/usr/share/swift`) to free disk;
- install `qemu-system-x86`, `qemu-utils` and `ovmf` from Ubuntu with apt;
- add a udev rule that makes `/dev/kvm` read/write for all users (GitHub's documented
  snippet for hardware acceleration), and check KVM through QMP `query-kvm`;
- download the Lima release archive (sha256 pinned) and the Ubuntu cloud image (digest
  pinned by Lima's own template) and run Lima as the runner user, without sudo;
- start 3 (probe) or 4 (full run) VMs with user-mode networking only: no bridges, no tap
  devices, no host firewall changes. SSH forwards bind to `127.0.0.1` on ports
  60021-60024 (full run) or 60031-60033 (probe);
- inside the VMs, install packages from the Ubuntu archive and pkgs.k8s.io and pull images
  from registry.k8s.io; Docker Hub images are pulled once on the runner and imported into
  the VMs, to stay under anonymous pull limits;
- run a background sampler (vmstat, PSI, QEMU RSS/PSS) for the length of the job.

Nothing survives the job except the actions cache (Lima archive and cloud image) and the
uploaded artifact.

## Workflows

| Workflow | Trigger | What it does | Time |
|---|---|---|---|
| `lint.yml` | push, manual | `bash -n`, shellcheck, yamllint, actionlint (sha256-pinned), jq fixture tests | ~1 min |
| `probe.yml` | manual only | three parallel samples, each with three tiny VMs and no Kubernetes; settles the network, identity and snapshot questions cheaply | ~15-25 min |
| `s-l1.yml` | manual only | the full experiment: four VMs, two clusters, 20 warm restores plus power-on and cold cycles | ~100 min |

All workflows use `permissions: contents: read`, no repository secrets, and third-party
actions pinned by full commit SHA. Start them from the Actions tab or with
`gh workflow run probe.yml` / `gh workflow run s-l1.yml`. Keep the runner on
`ubuntu-24.04`; `ubuntu-latest` now points at 26.04, whose QEMU line is the one in
lima-vm/lima#5722.

### Probe steps

| Step | What it tests |
|---|---|
| P0 | runner facts (pool from the kernel suffix, CPU vendor, RAM, disk, `/mnt`), disk cleanup and `dd` throughput |
| P1 | QEMU install, KVM permission, QMP `query-kvm`, liburing linkage |
| P2 | Lima install, `limactl network create`, no sudo (a `sudo` shim on Lima's PATH logs and refuses), `create --set` |
| P3a-g | DHCP order, predicted eth0 MAC, lab0 ping/ARP/TCP/MTU, ARP flux without `arp_ignore`, manual VXLAN over lab0, eth0 alias fallback, host-to-lab routing, guest-to-host-loopback |
| P4 | identity: hostname override, machine-id, product_uuid, host key against Lima's pin |
| P5 | running snapshots: create, vm-state size, restore cycles with SSH-back time, boot_id, markers, clock offset before/after the step |
| P6 | power paths: lease stickiness across stop/start, start then loadvm, RAM snapshot applied while stopped, stopped snapshots |
| P7 | pre-seeded `leases.json` pins a VM's DHCP address |
| P8 | 2 GiB over lab0 alongside guest apt traffic, then QEMU health |
| P9 | `probe.json` with the answers and the decisions below |

Decision rules: lab0 works (P3b) means `lab_net=macvlan`; otherwise `eth0-alias` if P3e
passes; otherwise `dhcp-pinned` if P7 passes. Running restores that keep boot_id and reset
the markers (P5) mean reset recipe A; otherwise the full run uses cold restores.

## Reading results

Each job writes a summary on the run page and uploads an artifact (14 days):

- **probe** → `probe-<run id>-<sample>`: `probe.json` (runner facts, the `decisions` and
  `answers` objects, per-step status), `facts.jsonl` (every recorded check as
  `{s: step, k: key, v: value}`), `runner.json`, `kvm.json`, `disk.json` and `logs/`.
- **s-l1** → `s-l1-<run id>-<attempt>`: `results.json` (config, bring-up timings,
  baseline, one entry per cycle, RAM per VM and for the host, criteria C1-C6, verdict),
  `cycles.jsonl`, `cycles/` (per-cycle readiness polls, VXLAN facts, diagnostics for slow
  fresh pods and slow or missed readiness), `host-sampler.csv`, `qemu-sampler.csv`,
  `lima-attestation.json` and `logs/`. Each cycle also records kube-system container
  restarts, so restarts caused by a restore or a clock step are visible.

`gh run download <run id> -D <folder>` fetches them; `jq .answers probe.json` or
`jq '.criteria, .verdict' results.json` is usually all you need. The full run exits
non-zero only on RED; criterion failures are data, not step failures.

Artifacts never contain the Lima SSH private key, kubeconfigs, disks or image tarballs.
Bootstrap tokens are masked in the log and redacted in files.

## Layout

```
.github/workflows/   lint.yml, probe.yml, s-l1.yml
lima/node.yaml       the only Lima template; per-node values come from --set
k8s/                 kubeadm config and test workload templates
jq/                  readiness predicate, probe answers, verdict
scripts/lib.sh       topology, timers, Lima and SSH wrappers, recording helpers
scripts/host/        runner-side setup (guard, facts, disk, QEMU, Lima, sampler, images)
scripts/guest/       run inside VMs over SSH (node prep, facts, VXLAN facts, a python3 ARP probe)
scripts/*.sh         probe, bring-up, baseline, snapshot, cycles, report, collect
```

## Known limits

- Nested virtualisation on GitHub-hosted runners is documented as experimental. Runs may
  land on Azure or AWS hosts and on Intel or AMD CPUs; every result records which.
- `limactl snapshot` is experimental in Lima 2.3.0. The harness checks restores with its
  own markers for that reason.
- On `user-v2` a guest can reach services bound to the host's loopback through the gateway
  address; the probe records this (P3g).
