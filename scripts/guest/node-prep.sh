#!/bin/bash
# Runs inside each guest as root:
#   ssh ... sudo env KUBE_MINOR=v1.37 KUBE_APT=1.37.3-1.1 KUBE_VERSION=1.37.3 LAB_IP=10.10.0.2N bash -s < node-prep.sh
# Minimal kubeadm node: Ubuntu containerd 2.x, kubeadm/kubelet/kubectl from pkgs.k8s.io.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
: "${KUBE_MINOR:?}" "${KUBE_APT:?}" "${KUBE_VERSION:?}" "${LAB_IP:?}"
APT=(apt-get -o DPkg::Lock::Timeout=300 -qy)

# Timers that would fire after every clock step, and anything that upgrades packages mid-run.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer motd-news.timer man-db.timer 2>/dev/null || true
systemctl mask --now unattended-upgrades.service 2>/dev/null || true
# The harness owns the guest clock (plain mode has no host sync; every restore is followed by a step).
# Guest NTP reaches the internet through user-v2 NAT (the probe saw NTPSynchronized=yes), and
# timesyncd resyncs on every clock change, so it would undo the aged (+1 d / +7 d) steps.
timedatectl set-ntp false 2>/dev/null || systemctl disable --now systemd-timesyncd.service

swapoff -a
sed -i '/\sswap\s/ s/^#*/#/' /etc/fstab
printf 'overlay\nbr_netfilter\n' >/etc/modules-load.d/k8s.conf
modprobe overlay
modprobe br_netfilter
printf '%s\n' 'net.bridge.bridge-nf-call-iptables = 1' 'net.bridge.bridge-nf-call-ip6tables = 1' \
  'net.ipv4.ip_forward = 1' >/etc/sysctl.d/90-k8s.conf
sysctl -q --system

"${APT[@]}" update
"${APT[@]}" install containerd jq curl gpg conntrack socat ethtool iputils-arping netcat-openbsd
major=$(containerd --version | grep -oE ' v?[0-9]+\.[0-9]+\.[0-9]+' | head -1 | tr -dc '0-9.' | cut -d. -f1)
[ "$major" -ge 2 ] || { echo "containerd major $major < 2" >&2; exit 1; }
install -d /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
containerd config dump | grep -qE '^\s*SystemdCgroup\s*=\s*true'

install -d -m 0755 /etc/apt/keyrings /var/lib/sl1
curl -fsSL --retry 3 "https://pkgs.k8s.io/core:/stable:/${KUBE_MINOR}/deb/Release.key" | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/${KUBE_MINOR}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
"${APT[@]}" update
"${APT[@]}" install "kubelet=${KUBE_APT}" "kubeadm=${KUBE_APT}" "kubectl=${KUBE_APT}" cri-tools
apt-mark hold kubelet kubeadm kubectl >/dev/null
echo "KUBELET_EXTRA_ARGS=--node-ip=${LAB_IP}" >/etc/default/kubelet
systemctl enable kubelet
printf 'runtime-endpoint: unix:///run/containerd/containerd.sock\nimage-endpoint: unix:///run/containerd/containerd.sock\n' >/etc/crictl.yaml
kubeadm config images pull --kubernetes-version "v${KUBE_VERSION}"
echo "node-prep done: $(containerd --version | awk '{print $3}') kubelet $(kubelet --version | awk '{print $2}')"
