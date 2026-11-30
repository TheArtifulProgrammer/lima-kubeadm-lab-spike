#!/usr/bin/env bash
# Full run: write ready markers, then a running (RAM + disk) snapshot "ready" of every VM in parallel.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
load_config
: >"$WORK/nonces"
for n in "${NODES[@]}"; do
  nonce=$(cat /proc/sys/kernel/random/uuid)
  echo "$n $nonce" >>"$WORK/nonces"
  ssh_node "$n" "echo $nonce | sudo tee /var/lib/sl1/ready >/dev/null; sudo rm -f /var/lib/sl1/dirty; sync"
done
cm_open cp
kc cp delete configmap sl1-ready --ignore-not-found >/dev/null
kc cp create configmap sl1-ready --from-literal=nonce="$(awk '$1=="cp"{print $2}' "$WORK/nonces")"
# No SSH connection may be open while the snapshot is taken.
for n in "${NODES[@]}"; do cm_close "$n"; done
: >"$WORK/snap-create.txt"
pids=()
for n in "${NODES[@]}"; do
  ( t=$(now); rc=0
    LIMA_TIMEOUT=600 lima snapshot create "$n" --tag ready >"$OUT/logs/snap-create-$n.log" 2>&1 || rc=$?
    echo "$n $rc $(since "$t")" >>"$WORK/snap-create.txt" ) & pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
cat "$WORK/snap-create.txt"
fail=0
for n in "${NODES[@]}"; do
  read -r _ rc secs <<<"$(awk -v n="$n" '$1==n' "$WORK/snap-create.txt")"
  warn=$(grep -cE 'level=warn(ing)?.*msg="output:' "$OUT/logs/snap-create-$n.log" || true)
  listed=$(lima snapshot list "$n" --json 2>/dev/null | jq -s 'any(.[]; .tag=="ready")' || echo false)
  vms=$(vmstate_bytes "$n" ready)
  rec SNAP "create.$n" "$(jq -cn --argjson rc "$rc" --argjson s "$secs" --argjson w "$warn" --argjson l "$listed" \
    --argjson v "$vms" --argjson d "$(disk_bytes "$n")" '{rc:$rc, seconds:$s, warnings:$w, listed:$l, vmStateBytes:$v, diskBytes:$d}')"
  if [ "$rc" != 0 ] || [ "$warn" != 0 ] || [ "$listed" != true ] || [ "$vms" -le 0 ]; then
    echo "::error::snapshot ready of $n is not usable (rc=$rc warnings=$warn listed=$listed vm-state=$vms)"
    fail=1
  fi
done
exit "$fail"
