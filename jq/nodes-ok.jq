# Restore readiness predicate. Input (jq -s): [nodes list, node leases list].
# Args: $ts (guest epoch of the clock step), $want (expected node count).
# True when every node is Ready, carries no unreachable/not-ready taint and has renewed its
# Lease after the clock step (so a Ready=True left over from the snapshot does not count).
def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
(.[1].items | map({key: .metadata.name, value: (.spec.renewTime // "1970-01-01T00:00:00Z" | epoch)}) | from_entries) as $r
| (.[0].items | length) == $want
  and all(.[0].items[];
      ([.status.conditions[]? | select(.type == "Ready") | .status] == ["True"])
      and ([.spec.taints[]?.key] | any(. == "node.kubernetes.io/unreachable" or . == "node.kubernetes.io/not-ready") | not)
      and (($r[.metadata.name] // 0) >= ($ts | floor)))
