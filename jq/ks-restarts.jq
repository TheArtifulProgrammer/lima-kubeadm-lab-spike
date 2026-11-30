# Input: a PodList (kubectl get pods -o json). Output: {total, restarted: {"pod/container": {n, reason, finishedAt}}}
# with every container's restart count summed, and the restarted containers listed with their last termination.
[.items[] | .metadata.name as $p | .status.containerStatuses[]?
  | {key: "\($p)/\(.name)",
     value: {n: .restartCount, reason: (.lastState.terminated.reason // null), finishedAt: (.lastState.terminated.finishedAt // null)}}]
| {total: (map(.value.n) | add // 0), restarted: (map(select(.value.n > 0)) | from_entries)}
