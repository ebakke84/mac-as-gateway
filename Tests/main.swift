// Enkle tester for App/Sources/Models.swift. Kjøres i CI på en Mac:
//   swiftc -o /tmp/modeltests App/Sources/Models.swift Tests/main.swift && /tmp/modeltests
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { return }
    print("FEIL (linje \(line)): \(what)")
    failures += 1
}

// Option 43 for UniFi
check(DhcpHelpers.unifiHex("192.168.15.10") == "0104c0a80f0a", "unifiHex 192.168.15.10")
check(DhcpHelpers.unifiHex("10.0.0.5") == "01040a000005", "unifiHex 10.0.0.5")
check(DhcpHelpers.unifiHex("999.0.0.1") == nil, "unifiHex ugyldig")
check(DhcpHelpers.unifiHex("10.0.0.0/24") == nil, "unifiHex med prefiks")

// Rå hex
check(DhcpHelpers.isValidHex("01:04:C0:A8:0F:0A"), "hex med kolon")
check(DhcpHelpers.normalizedHex("01:04 C0-a8") == "0104c0a8", "normalisering")
check(!DhcpHelpers.isValidHex("0104c"), "oddetall hex-tegn")
check(!DhcpHelpers.isValidHex(""), "tom hex")
check(!DhcpHelpers.isValidHex("zz"), "ikke-hex")

// DHCP-område og Macens adresse
check(DhcpHelpers.range(for: "192.168.50.1") == ("192.168.50.100", "192.168.50.200"), "område .1")
check(DhcpHelpers.range(for: "10.0.0.150") == ("10.0.0.10", "10.0.0.99"), "område når Macen er i .100–.200")
check(DhcpHelpers.isValidMacAddress("192.168.50.1"), "gyldig Mac-adresse")
check(!DhcpHelpers.isValidMacAddress("192.168.50.0"), ".0 er ugyldig")
check(!DhcpHelpers.isValidMacAddress("192.168.50.255"), ".255 er ugyldig")
check(!DhcpHelpers.isValidMacAddress("192.168.50.1/24"), "prefiks er ugyldig")

// Ressurs-IP/subnett
for ok in ["10.0.0.1", "10.0.0.0/16", "1.2.3.4/32", "10.20.0.0/1"] {
    check(Instructions.isValidTarget(ok), "gyldig: \(ok)")
}
for bad in ["", "10.0.0.256", "1.2.3", "1.2.3.4.5", "10.0.0.0/0", "10.0.0.0/33", "+1.2.3.4", "1.2.3.4/", "a.b.c.d", "1234.1.1.1"] {
    check(!Instructions.isValidTarget(bad), "ugyldig: \(bad)")
}

// Nettmasker og rutekommandoer
check(Instructions.mask(32) == "255.255.255.255", "maske /32")
check(Instructions.mask(24) == "255.255.255.0", "maske /24")
check(Instructions.mask(20) == "255.255.240.0", "maske /20")
check(Instructions.mask(1) == "128.0.0.0", "maske /1")
let win = Instructions.routes(for: .windows, target: "10.20.0.0/16", gateway: "192.168.1.50")
check(win.add == "route add 10.20.0.0 mask 255.255.0.0 192.168.1.50", "Windows subnett")
check(win.remove == "route delete 10.20.0.0", "Windows fjern")
let mac = Instructions.routes(for: .mac, target: "10.20.30.40", gateway: "192.168.1.50")
check(mac.add == "sudo route -n add -host 10.20.30.40 192.168.1.50", "macOS vert")
let lin = Instructions.routes(for: .linux, target: "10.20.0.0/16", gateway: "192.168.1.50")
check(lin.add == "sudo ip route add 10.20.0.0/16 via 192.168.1.50", "Linux subnett")

// Tilstandsfil
let info = GatewayInfo(["MODE": "vpn", "TARGET": "full", "VPN_IFS": "utun4,utun5", "KILL_SWITCH": "1",
                        "DHCP": "1", "DHCP_DNS": "10.8.0.53,1.1.1.1", "STARTED": "1000"])
check(info.mode == .vpn, "modus vpn")
check(info.vpnIfs == ["utun4", "utun5"], "flere tunneler")
check(info.killSwitch, "kill switch")
check(info.dhcp && info.dhcpDns.count == 2, "DHCP og DNS-liste")
check(info.started == Date(timeIntervalSince1970: 1000), "starttid")
check(GatewayInfo(["TARGET": "full"]).mode == .vpn, "eldre tilstandsfil uten MODE")
check(GatewayInfo(["MODE": "plain"]).mode == .plain, "ren gateway")

// Leases: bare gjeldende økt og riktig nett
let now = Date().timeIntervalSince1970
let started = Date(timeIntervalSince1970: now - 600)
func hex(_ t: TimeInterval) -> String { String(format: "0x%llx", UInt64(t)) }
let leaseFile = """
{
\tname=UAP-AC-Lite
\tip_address=192.168.50.100
\thw_address=1,74:83:c2:aa:bb:cc
\tlease=\(hex(now - 300 + 3600))
}
{
\tname=gammel-okt
\tip_address=192.168.50.101
\thw_address=1,74:83:c2:00:00:01
\tlease=\(hex(now - 1200 + 3600))
}
{
\tname=utlopt
\tip_address=192.168.50.102
\thw_address=1,74:83:c2:00:00:02
\tlease=\(hex(now - 10))
}
{
\tname=annet-nett
\tip_address=192.168.2.5
\thw_address=1,aa:bb:cc:dd:ee:ff
\tlease=\(hex(now - 100 + 3600))
}
"""
let path = NSTemporaryDirectory() + "modeltests-leases"
try? leaseFile.write(toFile: path, atomically: true, encoding: .utf8)
let leases = DhcpLease.load(prefix: "192.168.50.", since: started, path: path)
check(leases.map(\.name) == ["UAP-AC-Lite"], "leases: fikk \(leases.map(\.name))")
check(leases.first?.mac == "74:83:c2:aa:bb:cc", "MAC uten hardware-type")
check(DhcpLease.load(prefix: "192.168.50.", path: path).count == 2, "uten starttid: begge gyldige i nettet")

if failures == 0 {
    print("Alle modelltester OK")
} else {
    print("\(failures) test(er) feilet")
    exit(1)
}
