#!/usr/bin/env bash
# P0: runner facts -> $OUT/runner.json. Exits 2 when /dev/kvm is missing and REQUIRE_KVM=1.
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"

kernel=$(uname -r)
case $kernel in
  *-azure) pool=azure ;;
  *-aws) pool=aws ;;
  *) pool=unknown ;;
esac
cpu=$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')
vendor=$(grep -m1 vendor_id /proc/cpuinfo | awk '{print $3}')
case $vendor in GenuineIntel) vendor=intel ;; AuthenticAMD) vendor=amd ;; esac
virt_flags=$(grep -cE 'vmx|svm' /proc/cpuinfo || true)
nested=$(cat /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested 2>/dev/null | head -1 || true)
kvm_ls=$(ls -l /dev/kvm 2>&1 || true)
mem_mib=$(free -m | awk '/^Mem:/{print $2}')
swap_mib=$(free -m | awk '/^Swap:/{print $2}')

{
  echo "== uname"; uname -a
  echo "== nproc"; nproc
  echo "== free"; free -m
  echo "== swap"; swapon --show || true
  echo "== df"; df -BG / /mnt 2>/dev/null || df -BG /
  echo "== lsblk"; lsblk -d -o NAME,SIZE,ROTA,MODEL || true
  echo "== mounts"; findmnt -o TARGET,SOURCE,FSTYPE,SIZE / /mnt 2>/dev/null || true
  echo "== cpu"; echo "$cpu ($vendor) virt-flags=$virt_flags nested=${nested:-n/a}"
  echo "== kvm"; echo "$kvm_ls"
  echo "== image"; echo "${ImageOS:-} ${ImageVersion:-}"
  echo "== os"; grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
} | tee "$OUT/logs/runner-facts.txt"

jq -n --arg kernel "$kernel" --arg pool "$pool" --arg cpu "$cpu" --arg vendor "$vendor" \
  --argjson nproc "$(nproc)" --argjson memMiB "$mem_mib" --argjson swapMiB "${swap_mib:-0}" \
  --argjson virtFlags "${virt_flags:-0}" --arg nested "${nested:-}" --arg kvm "$kvm_ls" \
  --argjson kvmPresent "$([ -e /dev/kvm ] && echo true || echo false)" \
  --arg imageOS "${ImageOS:-}" --arg imageVersion "${ImageVersion:-}" \
  --arg label "${RUNNER_LABEL:-}" --arg rootFreeG "$(df -BG --output=avail / | tail -1 | tr -dc 0-9)" \
  --arg mntFreeG "$(mountpoint -q /mnt && df -BG --output=avail /mnt | tail -1 | tr -dc 0-9)" \
  '{label:$label, kernel:$kernel, pool:$pool, cpu:$cpu, vendor:$vendor, nproc:$nproc, memMiB:$memMiB,
    swapMiB:$swapMiB, virtFlags:$virtFlags, nested:$nested, kvm:{present:$kvmPresent, ls:$kvm},
    image:{os:$imageOS, version:$imageVersion}, diskBefore:{rootFreeGiB:($rootFreeG|tonumber? // null),
    mntFreeGiB:($mntFreeG|tonumber? // null)}}' >"$OUT/runner.json"
cat "$OUT/runner.json"

if [ ! -e /dev/kvm ]; then
  echo "::error::no /dev/kvm on $kernel ($pool, $vendor)"
  [ "${REQUIRE_KVM:-1}" = 1 ] && exit 2
fi
exit 0
