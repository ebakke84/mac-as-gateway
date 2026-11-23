#!/bin/bash
# vpn-gateway.sh — gjør Macen til en midlertidig gateway inn i klient-VPN-en.
#
# Bruk:
#   sudo ./vpn-gateway.sh start <ressurs-IP/subnett | full> [LAN-grensesnitt]
#   sudo ./vpn-gateway.sh stop
#        ./vpn-gateway.sh status
#        ./vpn-gateway.sh detect <ressurs-IP/subnett | full> [LAN-grensesnitt]
#
# Eksempel:
#   sudo ./vpn-gateway.sh start 10.20.30.40
#   sudo ./vpn-gateway.sh start 10.20.0.0/16 en0
#   sudo ./vpn-gateway.sh start full              # all trafikk via VPN
#
# "detect" endrer ingenting og krever ikke sudo. Den skriver ut hva "start"
# ville brukt, som KEY=VALUE-linjer (brukes av Mac as Gateway-appen).
#
# Hva "start" gjør:
#   1. Finner hvilket grensesnitt (utunX) ressursen nås via, altså VPN-tunnelen.
#   2. Slår på IP-forwarding.
#   3. Legger inn en NAT-regel i pf slik at trafikk fra lokalnettet sendes
#      ut i VPN-en med Macens VPN-adresse som avsender, pluss MSS-clamping.
#   4. "stop" fjerner alt og setter forwarding tilbake slik det var.

set -euo pipefail

ANCHOR="com.apple/250.VpnGateway"   # lastes via nat-/scrub-anchor "com.apple/*" i standard /etc/pf.conf
STATE="/var/run/vpn-gateway.state"

die() { echo "Feil: $*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "Kjør scriptet med sudo."; }
state_get() { { sed -n "s/^$1=//p" "$STATE" 2>/dev/null || true; } | head -n1; }
is_tunnel() { [[ $1 == utun* || $1 == ppp* || $1 == ipsec* ]]; }
prefix_to_mask() {
  local p=$1 out="" i n
  for i in 1 2 3 4; do
    if (( p >= 8 )); then n=255; p=$(( p - 8 ))
    else n=$(( 256 - (1 << (8 - p)) )); (( p == 0 )) && n=0; p=0; fi
    out+="${out:+.}$n"
  done
  echo "$out"
}

# Fyller globale variabler: TARGET FULL PROBE VPN_IF LAN_IF LAN_IP LAN_MASK MTU MSS VPN_DNS WARN
detect() {
  TARGET="${1:-}"
  LAN_IF="${2:-}"
  WARN=""
  [[ -n $TARGET ]] || die "Oppgi ressurs-IP/subnett eller 'full'."

  if [[ $TARGET == full ]]; then
    # VPN-klienter legger ofte inn 0/1 + 128/0 i stedet for å bytte default-rute,
    # så vi spør etter en offentlig adresse i stedet for "default".
    FULL=1; PROBE=1.1.1.1
  else
    FULL=0
    [[ $TARGET =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] \
      || die "Ugyldig IP-adresse eller subnett: $TARGET"
    PROBE="${TARGET%%/*}"
  fi

  # 1. VPN-grensesnittet = det ruten til ressursen går via
  VPN_IF=$(route -n get "$PROBE" 2>/dev/null | awk '/interface:/{print $2}' || true)
  [[ -n $VPN_IF ]] || die "Fant ingen rute til $PROBE. Er VPN-en tilkoblet?"
  if ! is_tunnel "$VPN_IF"; then
    [[ $FULL -eq 0 ]] || die "Internett-trafikk går via $VPN_IF, ikke VPN-en. VPN-en er ikke tilkoblet, eller den er ikke full-tunnel."
    WARN="$PROBE nås via $VPN_IF, som ikke ser ut som en VPN-tunnel. Er VPN-en tilkoblet?"
  fi

  # 2. LAN-grensesnittet (der den andre enheten står)
  if [[ -z $LAN_IF ]]; then
    LAN_IF=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}' || true)
    # Ved full-tunnel-VPN går default-ruten via tunnelen; fall tilbake til en0
    if [[ -z $LAN_IF ]] || is_tunnel "$LAN_IF"; then
      LAN_IF=en0
    fi
  fi
  [[ $LAN_IF != "$VPN_IF" ]] \
    || die "$PROBE nås via $VPN_IF, som er det samme nettverkskortet som lokalnettet, ikke VPN-en. Er VPN-en tilkoblet?"
  LAN_IP=$(ipconfig getifaddr "$LAN_IF" 2>/dev/null || true)
  [[ -n $LAN_IP ]] || die "Fant ingen IP-adresse på $LAN_IF. Velg riktig nettverkskort."
  LAN_MASK=$(ipconfig getoption "$LAN_IF" subnet_mask 2>/dev/null || true)

  # 3. MTU på tunnelen → MSS-grense
  MTU=$(ifconfig "$VPN_IF" 2>/dev/null | awk '/mtu/{print $NF; exit}' || true)
  [[ $MTU =~ ^[0-9]+$ ]] || MTU=1400
  MSS=$(( MTU - 40 ))

  # 4. DNS-server fra VPN-en (bare relevant for full tunnel)
  VPN_DNS=""
  if [[ $FULL -eq 1 ]]; then
    VPN_DNS=$(scutil --dns 2>/dev/null | awk '/nameserver\[0\]/{print $3; exit}' || true)
  fi
}

print_kv() {
  printf 'TARGET=%s\nVPN_IF=%s\nLAN_IF=%s\nLAN_IP=%s\nLAN_MASK=%s\nMTU=%s\nMSS=%s\nVPN_DNS=%s\n' \
    "$TARGET" "$VPN_IF" "$LAN_IF" "$LAN_IP" "$LAN_MASK" "$MTU" "$MSS" "$VPN_DNS"
}

start() {
  need_root
  [[ ! -f $STATE ]] || die "Gatewayen er allerede startet. Stopp den først."
  detect "$@"
  [[ -z $WARN ]] || echo "Advarsel: $WARN"

  # Slå på IP-forwarding (husk gammel verdi)
  local old_fwd token
  old_fwd=$(sysctl -n net.inet.ip.forwarding)
  sysctl -w net.inet.ip.forwarding=1 >/dev/null

  # MSS-clamping + NAT: alt fra lokalnettet som skal ut i VPN-en får Macens VPN-adresse
  if ! {
    printf 'scrub on %s all max-mss %s\n' "$VPN_IF" "$MSS"
    printf 'nat on %s from (%s:network) to any -> (%s)\n' "$VPN_IF" "$LAN_IF" "$VPN_IF"
  } | pfctl -q -a "$ANCHOR" -f -; then
    sysctl -w net.inet.ip.forwarding="$old_fwd" >/dev/null
    die "Klarte ikke å laste pf-regelen."
  fi

  # Slå på pf med referanse-token (slik at vi ikke slår av pf for andre ved stop)
  token=$(pfctl -E 2>&1 | awk '/Token/{print $NF}' || true)

  { print_kv; printf 'OLD_FWD=%s\nTOKEN=%s\nSTARTED=%s\n' "$old_fwd" "$token" "$(date +%s)"; } > "$STATE"
  chmod 644 "$STATE"

  if [[ $FULL -eq 1 ]]; then
    cat <<EOF

Gateway aktiv (full tunnel).
  VPN-grensesnitt : $VPN_IF (MTU $MTU, MSS clampet til $MSS)
  LAN-grensesnitt : $LAN_IF ($LAN_IP)

Sett opp den ANDRE enheten manuelt (statisk IP) med:
  Gateway (ruter) : $LAN_IP
  Nettmaske       : ${LAN_MASK:-samme som lokalnettet}
  DNS             : ${VPN_DNS:-<VPN-ens DNS, se 'scutil --dns'>}
  Slå av IPv6 på enheten, ellers kan IPv6-trafikk gå utenom VPN-en.

OBS: Hvis VPN-en kobler fra, går trafikken fra enheten ut på vanlig internett.
Stopp med: sudo $0 stop
EOF
    return
  fi

  local net="${TARGET%%/*}" prefix=32 mask mac_add mac_del
  [[ $TARGET == */* ]] && prefix="${TARGET##*/}"
  mask=$(prefix_to_mask "$prefix")
  if [[ $TARGET == */* ]]; then
    mac_add="sudo route -n add -net $TARGET $LAN_IP"
    mac_del="sudo route -n delete -net $TARGET"
  else
    mac_add="sudo route -n add -host $TARGET $LAN_IP"
    mac_del="sudo route -n delete -host $TARGET"
  fi

  cat <<EOF

Gateway aktiv.
  VPN-grensesnitt : $VPN_IF (MTU $MTU, MSS clampet til $MSS)
  LAN-grensesnitt : $LAN_IF ($LAN_IP)
  Ressurs         : $TARGET

Legg inn en rute på den ANDRE enheten slik at ressursen nås via denne Macen:

  macOS:   $mac_add
  Linux:   sudo ip route add $TARGET via $LAN_IP
  Windows: route add $net mask $mask $LAN_IP   (ledetekst som administrator)

Fjern ruten igjen når du er ferdig:
  macOS:   $mac_del
  Linux:   sudo ip route del $TARGET
  Windows: route delete $net

Stopp med: sudo $0 stop
EOF
}

stop() {
  need_root
  [[ -f $STATE ]] || die "Gatewayen er ikke startet."
  local old_fwd token
  old_fwd=$(state_get OLD_FWD)
  token=$(state_get TOKEN)
  pfctl -q -a "$ANCHOR" -F all 2>/dev/null || true
  if [[ -n $token ]]; then
    pfctl -q -X "$token" 2>/dev/null || true
  fi
  sysctl -w net.inet.ip.forwarding="${old_fwd:-0}" >/dev/null
  rm -f "$STATE"
  echo "Gateway stoppet. Forwarding satt tilbake til ${old_fwd:-0}, NAT-regel fjernet."
  echo "Husk å fjerne ruten (eller gateway-innstillingen) på den andre enheten også."
}

status() {
  echo "IP-forwarding: $(sysctl -n net.inet.ip.forwarding)"
  if [[ -f $STATE ]]; then
    echo "Gatewayen er aktiv."
    echo "--- Lagret tilstand ---"
    cat "$STATE"
  else
    echo "Gatewayen er ikke startet."
  fi
  if [[ $EUID -eq 0 ]]; then
    echo "--- NAT-regler i anchor $ANCHOR ---"
    pfctl -a "$ANCHOR" -s nat 2>/dev/null || true
  fi
}

case "${1:-}" in
  start)  shift; start "$@" ;;
  stop)   stop ;;
  status) status ;;
  detect) shift; detect "$@"; print_kv; printf 'WARN=%s\n' "$WARN" ;;
  *)
    echo "Bruk: sudo $0 {start <ressurs-IP/subnett|full> [LAN-if] | stop | status | detect <ressurs-IP/subnett|full> [LAN-if]}"
    exit 1 ;;
esac
