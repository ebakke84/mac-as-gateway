#!/bin/bash
# Ende-til-ende-test på en ekte Mac (GitHub Actions): lager et virtuelt kabelpar
# (feth0 <-> feth1), starter ren gateway med DHCP + UniFi option 43 på feth0,
# henter adresse som DHCP-klient på feth1, og sjekker at alt ryddes opp ved stop.
set -euo pipefail
cd "$(dirname "$0")/.."
S=./scripts/vpn-gateway.sh
SERVER_IF=feth0
CLIENT_IF=feth1
NET=192.168.77
UNIFI=192.168.15.10
EXPECTED_43="0104c0a80f0a"

step() { echo; echo "=== $* ==="; }
on_exit() {
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    step "FEILET – diagnostikk"
    sudo cat /var/log/vpn-gateway-bootpd.log 2>/dev/null || true
    cat /var/run/vpn-gateway.state 2>/dev/null || true
    ifconfig "$SERVER_IF" 2>/dev/null || true
    ifconfig "$CLIENT_IF" 2>/dev/null || true
    sudo "$S" stop 2>/dev/null || true
  fi
  sudo ipconfig set "$CLIENT_IF" NONE 2>/dev/null || true
  sudo ifconfig "$CLIENT_IF" destroy 2>/dev/null || true
  sudo ifconfig "$SERVER_IF" destroy 2>/dev/null || true
  exit $rc
}
trap on_exit EXIT

step "Lager virtuelt kabelpar"
sudo ifconfig "$SERVER_IF" create
sudo ifconfig "$CLIENT_IF" create
sudo ifconfig "$SERVER_IF" peer "$CLIENT_IF"
sudo ifconfig "$SERVER_IF" up
sudo ifconfig "$CLIENT_IF" up

step "detect (uten sudo)"
"$S" detect plain "$SERVER_IF" --dhcp "$NET.1" --unifi "$UNIFI"

step "Feil skal stoppes: DHCP på Macens egen internettforbindelse"
UPLINK=$("$S" detect plain | sed -n 's/^UPLINK_IF=//p')
if "$S" detect plain "$UPLINK" --dhcp "$NET.1" 2>/dev/null; then echo "Burde feilet"; exit 1; fi

step "start ren gateway med DHCP"
FWD_BEFORE=$(sysctl -n net.inet.ip.forwarding)
sudo "$S" start plain "$SERVER_IF" --dhcp "$NET.1" --unifi "$UNIFI"
"$S" status
ifconfig "$SERVER_IF" | grep "inet $NET.1 "
[[ $(sysctl -n net.inet.ip.forwarding) == 1 ]]
sudo pfctl -a com.apple/250.VpnGateway -s nat | tee /tmp/nat.txt
grep -q "nat on $UPLINK" /tmp/nat.txt
pgrep -x bootpd

step "DHCP-klient på $CLIENT_IF"
sudo ipconfig set "$CLIENT_IF" DHCP
ip=""
for _ in $(seq 1 40); do
  ip=$(ipconfig getifaddr "$CLIENT_IF" 2>/dev/null || true)
  [[ $ip == $NET.* ]] && break
  sleep 1
done
echo "Klienten fikk: ${ip:-ingenting}"
[[ $ip == $NET.* ]]
(( ${ip##*.} >= 100 && ${ip##*.} <= 200 ))

step "DHCP-pakken klienten fikk"
ipconfig getpacket "$CLIENT_IF" | tee /tmp/packet.txt
grep -q "router (ip_mult): {$NET.1}" /tmp/packet.txt

step "Tildelte adresser"
sudo ls -la /var/db | grep -i -E "lease|dhcp" || true
cat /var/db/dhcpd_leases 2>/dev/null || echo "(ingen /var/db/dhcpd_leases)"

step "Option 43 slik et UniFi-AP ber om den"
# macOS sin egen DHCP-klient ber ikke om option 43, så vi bruker en testklient
# som ber om den på samme måte som UniFi-enheter.
sudo ipconfig set "$CLIENT_IF" NONE
sudo ifconfig "$CLIENT_IF" inet "$NET.150" netmask 255.255.255.0
sudo python3 scripts/dhcp-probe.py "$CLIENT_IF" "$NET.150" "$NET.1" | tee /tmp/probe.txt
grep -q "^43=$EXPECTED_43$" /tmp/probe.txt
grep -q "^3=$(printf '%02x' ${NET//./ } 1)$" /tmp/probe.txt
echo "Option 43 = $EXPECTED_43 ✓"

step "bootpd-logg"
sudo tail -n 30 /var/log/vpn-gateway-bootpd.log || true

step "stop og opprydding"
sudo "$S" stop
if pgrep -x bootpd; then echo "bootpd kjører fortsatt"; exit 1; fi
if ifconfig "$SERVER_IF" | grep -q "inet $NET.1 "; then echo "Adressen ble ikke fjernet"; exit 1; fi
[[ $(sysctl -n net.inet.ip.forwarding) == "$FWD_BEFORE" ]]
[[ -z $(sudo pfctl -a com.apple/250.VpnGateway -s nat 2>/dev/null) ]]
[[ ! -f /var/run/vpn-gateway.state ]]

step "ALT OK"
