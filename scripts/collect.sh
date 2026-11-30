#!/usr/bin/env bash
# Copy Lima/QEMU logs into $OUT/logs and redact. Never copies $LIMA_HOME/_config/user (private key),
# admin.conf, disks or image tarballs: those stay in LIMA_HOME / WORK, which are not uploaded.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
set +e
trap - ERR
d="$OUT/logs/lima"
mkdir -p "$d"
if [ -d "$LIMA_HOME" ]; then
  for inst in "$LIMA_HOME"/*/; do
    n=$(basename "$inst")
    case $n in _*) continue ;; esac
    for f in ha.stderr.log ha.stdout.log lima.yaml; do
      [ -f "$inst/$f" ] && cp "$inst/$f" "$d/$n.$f"
    done
    for f in serial.log serialp.log serialv.log; do
      [ -f "$inst/$f" ] && tail -n 500 "$inst/$f" >"$d/$n.$f"
    done
    [ -f "$inst/ssh.known_hosts" ] && cp "$inst/ssh.known_hosts" "$d/$n.ssh.known_hosts"
  done
  for net in "$LIMA_HOME"/_networks/*/; do
    [ -d "$net" ] || continue
    nn=$(basename "$net")
    cp "$net"/*.log "$d/" 2>/dev/null
    [ -f "$net/leases.json" ] && cp "$net/leases.json" "$d/$nn.leases.json"
  done
  [ -f "$LIMA_HOME/_config/networks.yaml" ] && cp "$LIMA_HOME/_config/networks.yaml" "$d/"
fi
# Cluster state and kubelet journals at the end of the run, over fresh SSH connections.
if [ -s "$OUT/config.json" ] && [ -s "$WORK/known_hosts" ]; then
  load_config
  for n in "${NODES[@]}"; do
    SSH_TIMEOUT=30 ssh_node "$n" sudo journalctl -u kubelet -n 300 --no-pager >"$OUT/logs/kubelet-$n.log" 2>&1
  done
  for c in "${CLUSTERS[@]}"; do
    SSH_TIMEOUT=30 ssh_node "$c" sudo kubectl --kubeconfig /etc/kubernetes/admin.conf get events -A --sort-by=.lastTimestamp >"$OUT/logs/events-$c.txt" 2>&1
    SSH_TIMEOUT=30 ssh_node "$c" sudo kubectl --kubeconfig /etc/kubernetes/admin.conf describe nodes >"$OUT/logs/describe-nodes-$c.txt" 2>&1
  done
fi
ps -eo user,pid,rss,args | grep -E '[l]imactl|[q]emu-system' >"$OUT/logs/processes.txt"
df -h >"$OUT/logs/df-end.txt"
free -m >"$OUT/logs/free-end.txt"
# Redact anything that could carry a bootstrap token, CA hash or service-account JWT.
find "$OUT" -type f \( -name '*.log' -o -name '*.txt' -o -name '*.json' -o -name '*.jsonl' -o -name '*.yaml' \) -print0 \
  | while IFS= read -r -d '' f; do sed -i -E 's/(--token|--discovery-token-ca-cert-hash|--certificate-key)([ =])[^ "]+/\1\2<redacted>/g; s/[a-z0-9]{6}\.[a-z0-9]{16}/<redacted-token>/g; s/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}/<redacted-jwt>/g' "$f"; done
# Belt and braces: nothing that looks like a private key or kubeconfig may leave the runner.
if grep -rlE 'BEGIN [A-Z ]*PRIVATE KEY|client-key-data' "$OUT" >/dev/null 2>&1; then
  grep -rlE 'BEGIN [A-Z ]*PRIVATE KEY|client-key-data' "$OUT" | xargs rm -f
  echo "::warning::removed files that looked like keys or kubeconfigs from the artifact"
fi
du -sh "$OUT" 2>/dev/null
exit 0
