#!/usr/bin/env bash
# Background sampler for the whole job: host memory/swap/PSI and per-QEMU RSS/PSS every 5 s.
#   sampler.sh start | stop
# shellcheck source=../lib.sh
. "$(dirname "$0")/../lib.sh"

case ${1:-start} in
  start)
    echo "ts,memAvailKiB,swapFreeKiB,pswpin,pswpout,psiCpuAvg10,psiMemAvg10,psiIoAvg10" >"$OUT/host-sampler.csv"
    echo "ts,inst,pid,rssKiB,pssKiB" >"$OUT/qemu-sampler.csv"
    nohup vmstat -n -t 5 >"$OUT/vmstat.txt" 2>&1 &
    echo $! >"$WORK/vmstat.pid"
    nohup bash -c '
      out=$1
      psi() { awk -v k="$2" '"'"'$1=="some"{for(i=2;i<=NF;i++){split($i,a,"=");if(a[1]==k)print a[2]}}'"'"' "/proc/pressure/$1" 2>/dev/null || echo; }
      while :; do
        ts=$(date +%s)
        ma=$(awk "/^MemAvailable:/{print \$2}" /proc/meminfo); sf=$(awk "/^SwapFree:/{print \$2}" /proc/meminfo)
        si=$(awk "/^pswpin /{print \$2}" /proc/vmstat); so=$(awk "/^pswpout /{print \$2}" /proc/vmstat)
        echo "$ts,$ma,$sf,$si,$so,$(psi cpu avg10),$(psi memory avg10),$(psi io avg10)" >>"$out/host-sampler.csv"
        for p in $(pgrep -f "[q]emu-system-x86_64.* -name " || true); do
          inst=$(tr "\0" "\n" <"/proc/$p/cmdline" 2>/dev/null | awk "prev==\"-name\"{print; exit}{prev=\$0}" | sed "s/^lima-//; s/,.*//")
          rss=$(awk "/^VmRSS:/{print \$2}" "/proc/$p/status" 2>/dev/null)
          pss=$(awk "/^Pss:/{print \$2}" "/proc/$p/smaps_rollup" 2>/dev/null)
          echo "$ts,$inst,$p,${rss:-0},${pss:-0}" >>"$out/qemu-sampler.csv"
        done
        sleep 5
      done' sampler "$OUT" >/dev/null 2>&1 &
    echo $! >"$WORK/sampler.pid"
    echo "sampler started"
    ;;
  stop)
    for f in sampler vmstat; do
      if [ -s "$WORK/$f.pid" ]; then kill "$(cat "$WORK/$f.pid")" 2>/dev/null || true; fi
    done
    echo "sampler stopped"
    ;;
  *) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
