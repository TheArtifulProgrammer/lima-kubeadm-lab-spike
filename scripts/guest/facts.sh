#!/bin/bash
# Runs inside a guest as root (ssh ... sudo bash -s < facts.sh). Prints key=value lines;
# the host turns them into JSON, so the guest needs no jq.
set -u
kv() { printf '%s=%s\n' "$1" "$2"; }
mi() { awk -v k="$1:" '$1==k{print $2}' /proc/meminfo; }
ip4() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | paste -sd, -; }

kv hostname "$(hostname)"
kv machine_id "$(cat /etc/machine-id 2>/dev/null)"
kv boot_id "$(cat /proc/sys/kernel/random/boot_id)"
kv uptime_s "$(cut -d' ' -f1 /proc/uptime)"
kv product_uuid "$(cat /sys/class/dmi/id/product_uuid 2>/dev/null)"
kv product_uuid_file "$([ -e /sys/class/dmi/id/product_uuid ] && echo present || echo absent)"
kv kernel "$(uname -r)"
kv eth0_mac "$(cat /sys/class/net/eth0/address 2>/dev/null)"
kv eth0_ip "$(ip4 eth0)"
kv lab0_mac "$(cat /sys/class/net/lab0/address 2>/dev/null)"
kv lab0_ip "$(ip4 lab0)"
kv hostkeys_sha256 "$(cat /etc/ssh/ssh_host_*_key.pub 2>/dev/null | sha256sum | cut -c1-64)"
kv ready "$(cat /var/lib/sl1/ready 2>/dev/null)"
kv dirty "$(cat /var/lib/sl1/dirty 2>/dev/null)"
kv mem_total_kib "$(mi MemTotal)"
kv mem_avail_kib "$(mi MemAvailable)"
kv kubepods_mem_bytes "$(cat /sys/fs/cgroup/kubepods.slice/memory.current 2>/dev/null)"
kv oom_kill "$(awk '$1=="oom_kill"{print $2}' /proc/vmstat)"
kv ntp_synced "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
kv lab0_unit "$(systemctl is-active sl1-lab0.service 2>/dev/null)"
kv time "$(date +%s.%N)"
