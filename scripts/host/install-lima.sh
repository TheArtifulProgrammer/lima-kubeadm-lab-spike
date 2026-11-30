#!/usr/bin/env bash
# P2 (install): Lima release archive into a relocatable per-user prefix, verified by a pinned sha256.
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"
: "${LIMA_VERSION:?}" "${LIMA_SHA256:?}"
V=$LIMA_VERSION
f=lima-$V-Linux-x86_64.tar.gz
u=https://github.com/lima-vm/lima/releases/download/v$V
D=$HOME/.sl1/dl
P=$HOME/.sl1/runtime/lima/$V
mkdir -p "$D" "$P"

[ -s "$D/$f" ] || curl -fsSL --retry 3 -o "$D/$f" "$u/$f"
echo "$LIMA_SHA256  $D/$f" | sha256sum -c -
curl -fsSL --retry 3 -o "$D/SHA256SUMS" "$u/SHA256SUMS"
# The release notes print SHA256SUMS' own digest; pinned here for 2.3.0 only.
if [ "$V" = 2.3.0 ]; then
  echo "5f9eaa93d2b58986273347d0f139b95f8fb87f117d98897760dee8d5b9d45ca6  $D/SHA256SUMS" | sha256sum -c -
fi
(cd "$D" && sha256sum -c --ignore-missing SHA256SUMS)
if command -v gh >/dev/null && [ -n "${GH_TOKEN:-}" ]; then
  # Without a TTY gh prints nothing on success, so ask for JSON (one entry per verified
  # attestation) and record the exit code: rc 0 with at least one entry means verified.
  rc=0
  timeout 180 gh attestation verify --owner lima-vm --format json "$D/$f" \
    >"$OUT/lima-attestation.json" 2>"$OUT/lima-attestation.txt" || rc=$?
  echo "rc=$rc" >>"$OUT/lima-attestation.txt"
  n=$(jq 'if type == "array" then length else 0 end' "$OUT/lima-attestation.json" 2>/dev/null || true)
  rec LIMA attestation "{\"rc\":$rc,\"verified\":${n:-0}}"
  echo "attestation: rc=$rc, verified attestations: ${n:-0}"
  if [ "$rc" != 0 ] || [ "${n:-0}" -lt 1 ]; then
    echo "::warning::attestation check failed (the sha256 pin still holds); see lima-attestation.txt"
  fi
fi
tar -C "$P" -xzf "$D/$f"
# lib.sh puts $HOME/.sl1/runtime/lima/$LIMA_VERSION/bin first on PATH for later steps.
"$P/bin/limactl" --version | tee "$OUT/lima-version.txt"
