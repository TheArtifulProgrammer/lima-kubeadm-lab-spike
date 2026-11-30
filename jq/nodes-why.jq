# Companion to nodes-ok.jq: why a poll is not OK. Same input (jq -s: [nodes, leases]) and args.
# Prints one token per node: <name>:R=<Ready status>,T=<taint keys>,L=<lease renewTime minus $ts, s>.
def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
((.[1].items // []) | map({key: .metadata.name, value: (.spec.renewTime // "1970-01-01T00:00:00Z" | epoch)}) | from_entries) as $r
| [ (.[0].items // [])[]
    | "\(.metadata.name):R=\([.status.conditions[]? | select(.type == "Ready") | .status][0] // "none")"
      + ",T=\([.spec.taints[]?.key | sub("node.kubernetes.io/"; "")] | join("+"))"
      + ",L=\(($r[.metadata.name] // 0) - ($ts | floor))" ]
| if length == 0 then "no-nodes" else join(" ") end
