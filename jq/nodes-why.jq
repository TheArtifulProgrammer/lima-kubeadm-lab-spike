# Companion to nodes-ok.jq: why a poll is not OK. Same input (jq -s: [nodes, leases]) and args.
# Prints one token per node: <name>:R=<Ready status>[/<reason>/<message, 80 chars>],T=<taint key[/effect]>,
# L=<lease renewTime minus $ts, s>. The reason and message appear only when Ready is not True; spaces
# become underscores so each node stays one token. Effects: NS NoSchedule, NE NoExecute, PNS PreferNoSchedule.
def epoch: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
def eff: {"NoSchedule": "NS", "NoExecute": "NE", "PreferNoSchedule": "PNS"}[. // ""] // "";
((.[1].items // []) | map({key: .metadata.name, value: (.spec.renewTime // "1970-01-01T00:00:00Z" | epoch)}) | from_entries) as $r
| [ (.[0].items // [])[]
    | ([.status.conditions[]? | select(.type == "Ready")][0] // {}) as $rc
    | "\(.metadata.name):R=\($rc.status // "none")"
      + (if ($rc.status // "none") != "True"
         then "/\($rc.reason // "")/\(($rc.message // "")[0:80] | gsub("\\s+"; "_"))" else "" end)
      + ",T=\([.spec.taints[]? | (.key | sub("node.kubernetes.io/"; "")) + ((.effect | eff) as $e | if $e == "" then "" else "/" + $e end)] | join("+"))"
      + ",L=\(($r[.metadata.name] // 0) - ($ts | floor))" ]
| if length == 0 then "no-nodes" else join(" ") end
