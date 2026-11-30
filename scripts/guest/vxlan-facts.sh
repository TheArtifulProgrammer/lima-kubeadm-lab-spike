#!/bin/bash
# Runs inside a guest as root. Prints key=value lines about flannel's VXLAN device.
set -u
kv() { printf '%s=%s\n' "$1" "$2"; }
d=$(ip -d -j link show flannel.1 2>/dev/null)
kv vxlan_present "$([ -n "$d" ] && echo true || echo false)"
kv vxlan_local "$(printf '%s' "$d" | jq -r '.[0].linkinfo.info_data.local // empty' 2>/dev/null)"
# iproute2's JSON gives the underlying device by name ("lab0"); older versions give an ifindex.
kv vxlan_link "$(printf '%s' "$d" | jq -r '.[0].linkinfo.info_data.link // empty' 2>/dev/null)"
kv lab0_ifindex "$(cat /sys/class/net/lab0/ifindex 2>/dev/null)"
kv vxlan_port "$(printf '%s' "$d" | jq -r '.[0].linkinfo.info_data.port // empty' 2>/dev/null)"
kv vxlan_mtu "$(printf '%s' "$d" | jq -r '.[0].mtu // empty' 2>/dev/null)"
kv fdb_dsts "$(bridge -j fdb show dev flannel.1 2>/dev/null | jq -r '[.[].dst // empty] | unique | join(",")' 2>/dev/null)"
