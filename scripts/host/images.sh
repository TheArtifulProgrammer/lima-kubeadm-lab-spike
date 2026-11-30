#!/usr/bin/env bash
# Pull the Canal and curl images once on the runner and import them into every Kubernetes node,
# so that 4 VMs behind one NAT address do not each pull from Docker Hub anonymously.
# Expects $WORK/canal.yaml (clusters-up.sh downloads it).
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"
load_config
grep -oE 'image: *"?[^ "]+' "$WORK/canal.yaml" | awk '{print $2}' | tr -d '"' | sort -u >"$WORK/images.txt"
echo docker.io/curlimages/curl:8.16.0 >>"$WORK/images.txt"
cp "$WORK/images.txt" "$OUT/images.txt"
t=$(now)
while read -r img; do docker pull -q "$img"; done <"$WORK/images.txt"
mapfile -t imgs <"$WORK/images.txt"
docker save "${imgs[@]}" -o "$WORK/images.tar"
rec K8S imagesPullS "$(since "$t")"
rec K8S imagesTarBytes "$(stat -c %s "$WORK/images.tar")"
t=$(now)
import() {
  SSH_TIMEOUT=900 ssh_node "$1" "sudo sh -c 'cat >/var/tmp/images.tar && ctr -n k8s.io images import /var/tmp/images.tar; rc=\$?; rm -f /var/tmp/images.tar; exit \$rc'" \
    <"$WORK/images.tar" >"$OUT/logs/images-import-$1.log" 2>&1
}
targets=(cp w1 w2)
[ "${OPS_K8S:-1}" = 1 ] && targets+=(ops)
rc=0; pids=()
for n in "${targets[@]}"; do import "$n" & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || rc=1; done
rec K8S imagesImportS "$(since "$t")"
exit "$rc"
