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

step "pf-regler for «Én ressurs» og «Alt via VPN» på ekte pfctl"
# Runneren har ingen VPN, men pf godtar regler for tunneler som ikke finnes ennå.
sudo env VPN_GATEWAY_SOURCE_ONLY=1 bash -c '
  set -euo pipefail
  source scripts/vpn-gateway.sh
  A=com.apple/251.VpnGatewayTest
  VPN_IFS=utun98,utun99; LAN_IF=feth0; UPLINK_IF=en0
  for MODE in resource vpn; do
    FULL_TUNNEL=0
    echo "--- $MODE"
    pf_rules | tee /dev/stderr | pfctl -q -a "$A" -f -
    pfctl -a "$A" -s nat 2>/dev/null | grep -q "nat on utun99"
  done
  pfctl -a "$A" -s nat 2>/dev/null | grep -q "nat on en0 .* to any -> "

  echo "--- vpn, full-tunnel (kill switch)"
  MODE=vpn FULL_TUNNEL=1
  kill_switch_active
  pf_rules | tee /dev/stderr | pfctl -q -a "$A" -f -
  pfctl -a "$A" -s rules 2>/dev/null | tee /dev/stderr | grep -q "block drop out quick on en0"
  # Ingen generell NAT ut på opplinken – bare til nettet Macen står på
  if pfctl -a "$A" -s nat 2>/dev/null | grep "nat on en0" | grep -q "to any -> "; then
    echo "Kill switch: fant generell NAT ut på en0"; exit 1
  fi
  pfctl -q -a "$A" -F all
'

step "Ugyldig ressurs avvises"
if "$S" detect 999.1.1.1 2>/dev/null; then echo "Burde feilet"; exit 1; fi
if "$S" detect 10.0.0.0/33 2>/dev/null; then echo "Burde feilet"; exit 1; fi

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
sudo python3 scripts/dhcp-probe.py "$CLIENT_IF" | tee /tmp/probe.txt
grep -q "^yiaddr=$NET\." /tmp/probe.txt
grep -q "^43=$EXPECTED_43$" /tmp/probe.txt
grep -q "^3=$(printf '%02x' ${NET//./ } 1)$" /tmp/probe.txt
echo "Option 43 = $EXPECTED_43 ✓"

step "bootpd-logg"
sudo tail -n 30 /var/log/vpn-gateway-bootpd.log || true

step "Slipp klientadressen"
# Ellers har Macen fortsatt en adresse i kabelnettet på feth1, og kollisjonssjekken
# ville (riktig nok) stoppe neste start.
sudo ipconfig set "$CLIENT_IF" NONE
sleep 1

step "stop og opprydding"
sudo "$S" stop
if pgrep -x bootpd; then echo "bootpd kjører fortsatt"; exit 1; fi
if ifconfig "$SERVER_IF" | grep -q "inet $NET.1 "; then echo "Adressen ble ikke fjernet"; exit 1; fi
[[ $(sysctl -n net.inet.ip.forwarding) == "$FWD_BEFORE" ]]
[[ -z $(sudo pfctl -a com.apple/250.VpnGateway -s nat 2>/dev/null) ]]
[[ ! -f /var/run/vpn-gateway.state ]]

step "Gjenoppretting etter krasj (tilstandsfil borte, DHCP-server gjenglemt)"
sudo "$S" start plain "$SERVER_IF" --dhcp "$NET.1" >/dev/null
OLD_PID=$(sed -n 's/^BOOTPD_PID=//p' /var/run/vpn-gateway.state)
sudo rm -f /var/run/vpn-gateway.state          # simulerer at Macen/appen krasjet
"$S" detect plain "$SERVER_IF" --dhcp "$NET.1" | grep "^WARN=.*gjenglemt"
sudo "$S" start plain "$SERVER_IF" --dhcp "$NET.1" >/dev/null
if ps -p "$OLD_PID" >/dev/null; then echo "Gammel bootpd ble ikke stoppet"; exit 1; fi
[[ $(pgrep -x bootpd | wc -l | tr -d ' ') == 1 ]]
sudo "$S" stop >/dev/null
if pgrep -x bootpd; then echo "bootpd kjører fortsatt"; exit 1; fi
sudo sysctl -w net.inet.ip.forwarding="$FWD_BEFORE" >/dev/null   # første kjøring ble aldri stoppet

step "Tilbakerulling når start feiler underveis"
# Port 67 opptatt av en annen prosess => bootpd kan ikke starte => alt skal rulles tilbake
sudo python3 -c 'import socket,time; s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(("0.0.0.0",67)); time.sleep(30)' &
BLOCKER=$!
sleep 1
if sudo "$S" start plain "$SERVER_IF" --dhcp "$NET.1"; then
  echo "(bootpd startet likevel; hopper over tilbakerullingssjekken)"
  sudo "$S" stop >/dev/null
else
  [[ ! -f /var/run/vpn-gateway.state ]]
  [[ $(sysctl -n net.inet.ip.forwarding) == "$FWD_BEFORE" ]]
  if ifconfig "$SERVER_IF" | grep -q "inet $NET.1 "; then echo "Adressen ble ikke fjernet"; exit 1; fi
  [[ -z $(sudo pfctl -a com.apple/250.VpnGateway -s nat 2>/dev/null) ]]
  echo "Tilbakerulling OK"
fi
sudo kill "$BLOCKER" 2>/dev/null || true

step "ALT OK"
