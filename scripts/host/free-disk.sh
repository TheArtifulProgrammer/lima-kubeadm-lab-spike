#!/usr/bin/env bash
# Free disk on the ephemeral runner, place LIMA_HOME on the larger filesystem, measure it.
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"
MIN_FREE_GB=${MIN_FREE_GB:-30}

before=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
t=$(now)
# Toolchains the lab never uses, deleted only when / is short of space (this takes 1-3 min, and
# public 4-vCPU runners already had 85-88 GiB free in the probe). Only the throwaway runner VM is touched.
if [ "$before" -lt "$MIN_FREE_GB" ] || [ "${FREE_DISK_FORCE:-0}" = 1 ]; then
  sudo rm -rf /usr/local/lib/android /usr/share/dotnet /opt/ghc /usr/local/.ghcup \
    /opt/hostedtoolcache/CodeQL /usr/share/swift
fi
freed_s=$(since "$t")
root_free=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
mnt_free=0
if mountpoint -q /mnt; then mnt_free=$(df -BG --output=avail /mnt | tail -1 | tr -dc 0-9); fi

if [ "${mnt_free:-0}" -gt "$root_free" ]; then
  sudo mkdir -p /mnt/sl1 && sudo chown "$(id -u):$(id -g)" /mnt/sl1
  LIMA_HOME=/mnt/sl1/lima; fs=/mnt; free=$mnt_free
else
  LIMA_HOME=$HOME/.sl1/lima; fs=/; free=$root_free
fi
mkdir -p "$LIMA_HOME"
echo "LIMA_HOME=$LIMA_HOME" >>"${GITHUB_ENV:-/dev/null}"
echo "free-disk: / ${before}G -> ${root_free}G in ${freed_s}s; /mnt ${mnt_free}G; LIMA_HOME=$LIMA_HOME"

# 1 GiB direct-I/O write and read on the LIMA_HOME filesystem (loadvm time is disk-bound).
f="$LIMA_HOME/.ddtest"
w=$(dd if=/dev/zero of="$f" bs=1M count=1024 oflag=direct conv=fsync 2>&1 | awk '/copied/{print $(NF-1), $NF}')
r=$(dd if="$f" of=/dev/null bs=1M iflag=direct 2>&1 | awk '/copied/{print $(NF-1), $NF}')
rm -f "$f"
to_mbps() { awk '{v=$1; u=$2; if (u ~ /^GB/) v*=1000; else if (u ~ /^kB/) v/=1000; printf "%.0f", v}'; }
wm=$(echo "$w" | to_mbps); rm_=$(echo "$r" | to_mbps)
echo "free-disk: dd write $w, read $r"

jq -n --arg limaHome "$LIMA_HOME" --arg fs "$fs" --argjson rootBefore "$before" --argjson rootAfter "$root_free" \
  --argjson mnt "${mnt_free:-0}" --argjson free "$free" --argjson w "${wm:-0}" --argjson r "${rm_:-0}" \
  --argjson freedS "$freed_s" \
  '{limaHome:$limaHome, fs:$fs, rootFreeBeforeGiB:$rootBefore, rootFreeAfterGiB:$rootAfter, mntFreeGiB:$mnt,
    freeGiB:$free, writeMBps:$w, readMBps:$r, cleanupS:$freedS}' >"$OUT/disk.json"

if [ "$free" -lt "$MIN_FREE_GB" ]; then
  echo "::error::only ${free} GiB free on $fs for LIMA_HOME (need ${MIN_FREE_GB})"
  exit 2
fi
