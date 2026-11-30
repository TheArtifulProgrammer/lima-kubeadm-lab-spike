#!/usr/bin/env bash
# P1: QEMU from Ubuntu, then KVM access, then a functional KVM check through QMP.
# Packages first: a systemd update can make udev reset /dev permissions (runner-images #8670).
# Writes $OUT/kvm.json. With REQUIRE_KVM=1 (default) a missing or unusable KVM fails the step.
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"

t=$(now)
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -qqy --no-install-recommends ovmf qemu-system-x86 qemu-utils >/dev/null
apt_s=$(since "$t")
sudo modprobe kvm 2>/dev/null || true
if [ -e /dev/kvm ]; then
  echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
  sudo udevadm control --reload-rules
  sudo udevadm trigger --name-match=kvm
  sudo udevadm settle
fi
rw=false
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then rw=true; fi
kvm_mode=$(stat -c '%a %U:%G' /dev/kvm 2>/dev/null || echo missing)

# Functional check, not just "the file exists" (Lima itself only stats /dev/kvm).
qmp_ok=false
if [ "$rw" = true ]; then
  printf '%s\n' '{"execute":"qmp_capabilities"}' '{"execute":"query-kvm"}' '{"execute":"quit"}' \
    | timeout 30 qemu-system-x86_64 -machine q35,accel=kvm -m 64 -display none -nodefaults -S -qmp stdio \
        >"$OUT/logs/kvm-qmp.jsonl" 2>"$OUT/logs/kvm-qmp.stderr" || true
  if jq -s -e 'any(.[]; .return.enabled? == true and .return.present? == true)' "$OUT/logs/kvm-qmp.jsonl" >/dev/null 2>&1; then
    qmp_ok=true
  fi
fi

qemu_ver=$(qemu-system-x86_64 --version | head -1)
pkgs=$(dpkg-query -W -f='${Package}=${Version}\n' qemu-system-x86 ovmf qemu-utils | paste -sd' ' -)
liburing=$(ldd "$(command -v qemu-system-x86_64)" | grep -c liburing || true)
echo "install-qemu: $qemu_ver; $pkgs; liburing linked: $liburing; /dev/kvm $kvm_mode rw=$rw qmp=$qmp_ok; apt ${apt_s}s"

jq -n --arg qemu "$qemu_ver" --arg pkgs "$pkgs" --argjson liburing "$([ "$liburing" -gt 0 ] && echo true || echo false)" \
  --argjson rw "$rw" --argjson qmp "$qmp_ok" --arg mode "$kvm_mode" --argjson aptS "$apt_s" \
  --argjson present "$([ -e /dev/kvm ] && echo true || echo false)" \
  '{qemu:$qemu, packages:$pkgs, liburing:$liburing, kvm:{present:$present, mode:$mode, rw:$rw, qmpEnabled:$qmp}, aptS:$aptS}' \
  >"$OUT/kvm.json"

if [ "$qmp_ok" != true ]; then
  echo "::error::KVM is not usable (present=$( [ -e /dev/kvm ] && echo yes || echo no ), rw=$rw, qmp=$qmp_ok)"
  cat "$OUT/logs/kvm-qmp.stderr" 2>/dev/null || true
  [ "${REQUIRE_KVM:-1}" = 1 ] && exit 2
fi
exit 0
