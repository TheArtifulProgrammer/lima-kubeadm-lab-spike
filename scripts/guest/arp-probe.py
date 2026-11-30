#!/usr/bin/env python3
"""Broadcast ARP who-has TARGET out of IFACE and print the distinct MACs that answer, comma-separated.

Runs inside a guest as root, needs only python3:
    ssh ... sudo python3 - IFACE TARGET_IP SOURCE_IP [COUNT] [WAIT_S] < arp-probe.py
Every request is broadcast (no switch to unicast after the first reply), so a second responder
(ARP flux) is always seen.
"""
import socket
import struct
import sys
import time

ETH_P_ARP = 0x0806


def main():
    iface, target, source = sys.argv[1], sys.argv[2], sys.argv[3]
    count = int(sys.argv[4]) if len(sys.argv) > 4 else 3
    wait = float(sys.argv[5]) if len(sys.argv) > 5 else 1.0
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETH_P_ARP))
    s.bind((iface, ETH_P_ARP))
    mac = s.getsockname()[4]
    tip, sip = socket.inet_aton(target), socket.inet_aton(source)
    arp = struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + mac + sip + b"\x00" * 6 + tip
    req = b"\xff" * 6 + mac + struct.pack("!H", ETH_P_ARP) + arp
    seen = set()
    s.settimeout(0.1)
    for _ in range(count):
        s.send(req)
        end = time.time() + wait
        while time.time() < end:
            try:
                f = s.recv(2048)
            except socket.timeout:
                continue
            # Ethernet (14) + ARP: oper at 20, sender MAC 22-28, sender IP 28-32.
            if len(f) >= 42 and struct.unpack("!H", f[20:22])[0] == 2 and f[28:32] == tip:
                seen.add(":".join("%02x" % b for b in f[22:28]))
    print(",".join(sorted(seen)))


if __name__ == "__main__":
    main()
