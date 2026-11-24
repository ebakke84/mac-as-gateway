#!/usr/bin/env python3
"""Liten DHCP-testklient som oppfører seg som et UniFi-AP.

Bruk (som root):  dhcp-probe.py <grensesnitt>

Sender en DHCPDISCOVER som rå Ethernet-ramme direkte på grensesnittet (BPF),
med «parameter request list» som inkluderer option 43 og vendor class «ubnt».
Skriver ut opsjonene i DHCPOFFER-svaret som «kode=hex», én per linje,
og «yiaddr=<adresse>». Avslutter med 1 hvis det ikke kommer noe svar.

Rå rammer brukes fordi testen kjører begge ender av et virtuelt kabelpar på
samme Mac; vanlige sockets ville blitt rutet lokalt i stedet for ut på kabelen.
"""
import fcntl
import os
import random
import select
import struct
import sys
import time

# ioctl-er for /dev/bpf på macOS
BIOCGBLEN = 0x40044266
BIOCSETIF = 0x8020426C
BIOCIMMEDIATE = 0x80044270
BIOCSSEESENT = 0x80044277

FAKE_MAC = bytes.fromhex("7483c2000001")  # Ubiquiti-prefiks, så det ligner et AP


def open_bpf(iface: str):
    for i in range(256):
        try:
            fd = os.open(f"/dev/bpf{i}", os.O_RDWR)
            break
        except OSError:
            continue
    else:
        raise SystemExit("Fant ingen ledig /dev/bpf")
    fcntl.ioctl(fd, BIOCSETIF, struct.pack("16s16x", iface.encode()))
    fcntl.ioctl(fd, BIOCIMMEDIATE, struct.pack("I", 1))
    fcntl.ioctl(fd, BIOCSSEESENT, struct.pack("I", 0))  # ikke se våre egne rammer
    buflen = struct.unpack("I", fcntl.ioctl(fd, BIOCGBLEN, struct.pack("I", 0)))[0]
    return fd, buflen


def checksum(data: bytes) -> int:
    if len(data) % 2:
        data += b"\0"
    s = sum(struct.unpack(f"!{len(data) // 2}H", data))
    s = (s >> 16) + (s & 0xFFFF)
    s += s >> 16
    return ~s & 0xFFFF


def discover_frame(xid: int) -> bytes:
    dhcp = struct.pack(
        "!BBBBIHH4s4s4s4s16s64s128s",
        1, 1, 6, 0, xid, 0, 0x8000,         # BOOTREQUEST, ethernet, broadcast-flagg
        b"\0" * 4, b"\0" * 4, b"\0" * 4, b"\0" * 4,
        FAKE_MAC.ljust(16, b"\0"), b"\0" * 64, b"\0" * 128,
    )
    dhcp += b"\x63\x82\x53\x63"                 # magic cookie
    dhcp += bytes([53, 1, 1])                   # DHCPDISCOVER
    dhcp += bytes([55, 4, 1, 3, 6, 43])         # ber om maske, ruter, DNS, option 43
    dhcp += bytes([60, 4]) + b"ubnt"            # vendor class som UniFi
    dhcp += bytes([255])
    dhcp = dhcp.ljust(300, b"\0")

    udp = struct.pack("!HHHH", 68, 67, 8 + len(dhcp), 0) + dhcp  # UDP-sjekksum 0 = ingen
    ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0, 64, 17, 0,
                     b"\0" * 4, b"\xff" * 4)
    ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
    eth = b"\xff" * 6 + FAKE_MAC + b"\x08\x00"
    return eth + ip + udp


def parse_frames(buf: bytes):
    """Gir DHCP-nyttelasten i hver ramme i en BPF-buffer."""
    i = 0
    while i + 18 <= len(buf):
        caplen, _datalen, hdrlen = struct.unpack_from("IIH", buf, i + 8)
        frame = buf[i + hdrlen:i + hdrlen + caplen]
        i += (hdrlen + caplen + 3) & ~3
        if len(frame) < 14 + 20 + 8 or frame[12:14] != b"\x08\x00":
            continue
        ihl = (frame[14] & 0x0F) * 4
        if frame[14 + 9] != 17:
            continue
        udp = frame[14 + ihl:]
        sport, dport = struct.unpack("!HH", udp[:4])
        if sport == 67 and dport == 68:
            yield udp[8:]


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
    iface = sys.argv[1]
    fd, buflen = open_bpf(iface)
    xid = random.getrandbits(32)
    frame = discover_frame(xid)

    deadline = time.time() + 20
    next_send = 0.0
    while time.time() < deadline:
        if time.time() >= next_send:
            os.write(fd, frame)
            next_send = time.time() + 2
        ready, _, _ = select.select([fd], [], [], 0.5)
        if not ready:
            continue
        for dhcp in parse_frames(os.read(fd, buflen)):
            if len(dhcp) < 240 or dhcp[0] != 2 or struct.unpack("!I", dhcp[4:8])[0] != xid:
                continue
            print("yiaddr=" + ".".join(str(b) for b in dhcp[16:20]))
            for code, value in sorted(parse_options(dhcp).items()):
                print(f"{code}={value.hex()}")
            return 0
    print("Ingen svar fra DHCP-serveren", file=sys.stderr)
    return 1


if __name__ == "__main__":
    if os.geteuid() != 0:
        raise SystemExit("Må kjøres som root")
    sys.exit(main())
