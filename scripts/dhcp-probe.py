#!/usr/bin/env python3
"""Liten DHCP-testklient som ber om option 43 slik et UniFi-AP gjør.

Bruk (som root):  dhcp-probe.py <grensesnitt> <klient-IP> <server-IP>

Sender DHCPINFORM fra <klient-IP> (som allerede er satt på grensesnittet)
med «parameter request list» som inkluderer 43, og skriver ut opsjonene
i svaret som «kode=hex», én per linje. Avslutter med 1 hvis ingen svar.
"""
import os
import random
import socket
import struct
import subprocess
import sys
import time

IP_BOUND_IF = 25  # macOS


def mac_of(iface: str) -> bytes:
    out = subprocess.run(["ifconfig", iface], capture_output=True, text=True).stdout
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("ether "):
            return bytes(int(b, 16) for b in line.split()[1].split(":"))
    raise SystemExit(f"Fant ikke MAC-adressen til {iface}")


def build_inform(xid: int, client_ip: str, mac: bytes) -> bytes:
    pkt = struct.pack(
        "!BBBBIHH4s4s4s4s16s64s128s",
        1, 1, 6, 0,                    # op=BOOTREQUEST, htype=ethernet, hlen, hops
        xid, 0, 0,                     # xid, secs, flags
        socket.inet_aton(client_ip),   # ciaddr
        b"\0" * 4, b"\0" * 4, b"\0" * 4,
        mac.ljust(16, b"\0"),
        b"\0" * 64, b"\0" * 128,
    )
    opts = b"\x63\x82\x53\x63"                     # magic cookie
    opts += bytes([53, 1, 8])                      # DHCPINFORM
    opts += bytes([55, 5, 1, 3, 6, 43, 60])        # ber om bl.a. option 43
    opts += bytes([60, 4]) + b"ubnt"               # vendor class som UniFi
    opts += bytes([255])
    return pkt + opts


def parse_options(data: bytes) -> dict:
    opts, i = {}, 240
    while i < len(data):
        code = data[i]
        if code == 255:
            break
        if code == 0:
            i += 1
            continue
        length = data[i + 1]
        opts[code] = data[i + 2:i + 2 + length]
        i += 2 + length
    return opts


def main() -> int:
    iface, client_ip, server_ip = sys.argv[1:4]
    mac = mac_of(iface)
    xid = random.getrandbits(32)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.setsockopt(socket.IPPROTO_IP, IP_BOUND_IF, socket.if_nametoindex(iface))
    # macOS sin egen DHCP-klient holder 0.0.0.0:68; en mer spesifikk binding er lov
    # og får svaret, siden serveren svarer en DHCPINFORM direkte til klient-IP-en.
    sock.bind((client_ip, 68))
    sock.settimeout(1.0)

    request = build_inform(xid, client_ip, mac)
    deadline = time.time() + 15
    while time.time() < deadline:
        # Broadcast ut på kabelen (IP_BOUND_IF), slik at serveren mottar den på
        # sin kabelport – ikke via loopback, selv om begge ender er på samme Mac.
        sock.sendto(request, ("255.255.255.255", 67))
        try:
            while True:
                data, _ = sock.recvfrom(2048)
                if len(data) >= 240 and data[0] == 2 and struct.unpack("!I", data[4:8])[0] == xid:
                    for code, value in sorted(parse_options(data).items()):
                        print(f"{code}={value.hex()}")
                    return 0
        except socket.timeout:
            pass
    print("Ingen svar fra DHCP-serveren", file=sys.stderr)
    return 1


if __name__ == "__main__":
    if os.geteuid() != 0:
        raise SystemExit("Må kjøres som root")
    sys.exit(main())
