#!/bin/bash
# vpn-gateway.sh — gjør Macen til en midlertidig gateway for en annen enhet på lokalnettet.
#
# Bruk:
#   sudo ./vpn-gateway.sh start <ressurs-IP/subnett> [LAN-grensesnitt]   # én ressurs via VPN
#   sudo ./vpn-gateway.sh start full  [LAN-grensesnitt]                  # alt via VPN
#   sudo ./vpn-gateway.sh start plain [LAN-grensesnitt]                  # ren gateway, uten VPN
#   sudo ./vpn-gateway.sh stop
#        ./vpn-gateway.sh status
#        ./vpn-gateway.sh detect <ressurs-IP/subnett | full | plain> [LAN-grensesnitt]
#
# Moduser:
#   ressurs  Bare trafikk til én IP/ett subnett går via Macen og inn i VPN-en.
#            Den andre enheten får en egen rute til ressursen.
#   full     Den andre enheten bruker Macen som gateway. Trafikken følger Macens
#            ruting: det VPN-en ruter, går gjennom VPN-en; resten (ved split-tunnel)
#            går ut på vanlig internett.
#   plain    Den andre enheten bruker Macen som gateway, og all trafikk går ut på
#            vanlig internett. VPN-en brukes ikke.
#
# "detect" endrer ingenting og krever ikke sudo. Den skriver ut hva "start"
# ville brukt, som KEY=VALUE-linjer (brukes av Mac as Gateway-appen).

set -euo pipefail

ANCHOR="com.apple/250.VpnGateway"   # lastes via nat-/scrub-anchor "com.apple/*" i standard /etc/pf.conf
STATE="/var/run/vpn-gateway.state"

die() { echo "Feil: $*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "Kjør scriptet med sudo."; }
state_get() { { sed -n "s/^$1=//p" "$STATE" 2>/dev/null || true; } | head -n1; }
is_tunnel() { [[ $1 == utun* || $1 == ppp* || $1 == ipsec* ]]; }

route_iface() { route -n get "$1" 2>/dev/null | awk '/interface:/{print $2}' || true; }

iface_mtu() {
  local m
  m=$(ifconfig "$1" 2>/dev/null | awk '/mtu/{print $NF; exit}' || true)
  [[ $m =~ ^[0-9]+$ ]] && echo "$m" || echo 1400
}

prefix_to_mask() {
  local p=$1 out="" i n
  for i in 1 2 3 4; do
    if (( p >= 8 )); then n=255; p=$(( p - 8 ))
    else n=$(( 256 - (1 << (8 - p)) )); (( p == 0 )) && n=0; p=0; fi
    out+="${out:+.}$n"
  done
  echo "$out"
}

# VPN-tunneler som har en IPv4-adresse (systemets egne utun0-3 har bare IPv6)
tunnels_with_ipv4() {
  local i
  for i in $(ifconfig -l 2>/dev/null || true); do
    is_tunnel "$i" || continue
    if ifconfig "$i" 2>/dev/null | grep -q 'inet '; then echo "$i"; fi
  done
}

# Første default-rute som ikke går via en tunnel: "<grensesnitt> <ruter>"
physical_default() {
  { netstat -rn -f inet 2>/dev/null || true; } | awk '$1=="default"{print $4, $2}' \
    | while read -r i gw; do
        if ! is_tunnel "$i"; then echo "$i $gw"; break; fi
      done || true
}

# Fyller globale variabler:
#   MODE TARGET PROBE VPN_IF VPN_IFS FULL_TUNNEL UPLINK_IF ROUTER
#   LAN_IF LAN_IP LAN_MASK MTU MSS VPN_DNS WARN
detect() {
  TARGET="${1:-}"
  LAN_IF="${2:-}"
  WARN=""
  VPN_IF=""; VPN_IFS=""; VPN_DNS=""; MTU=""; MSS=""
  [[ -n $TARGET ]] || die "Oppgi ressurs-IP/subnett, 'full' eller 'plain'."

  case "$TARGET" in
    full|vpn) MODE=vpn;   TARGET=full ;;
    plain)    MODE=plain ;;
    *)
      MODE=resource
      [[ $TARGET =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$ ]] \
        || die "Ugyldig IP-adresse eller subnett: $TARGET"
      ;;
  esac

  # Vanlig internettforbindelse (opplink) og ruter
  local pd
  pd=$(physical_default)
  UPLINK_IF="${pd%% *}"
  ROUTER="${pd#* }"
  [[ -n $pd ]] || { UPLINK_IF=""; ROUTER=""; }

  # Går internett-trafikk (1.1.1.1) via en tunnel? Da er VPN-en full-tunnel.
  # (VPN-klienter legger ofte inn 0/1 + 128/0 i stedet for å bytte default-rute.)
  local inet_if
  inet_if=$(route_iface 1.1.1.1)
  if [[ -n $inet_if ]] && is_tunnel "$inet_if"; then FULL_TUNNEL=1; else FULL_TUNNEL=0; fi

  case "$MODE" in
    resource)
      PROBE="${TARGET%%/*}"
      VPN_IF=$(route_iface "$PROBE")
      [[ -n $VPN_IF ]] || die "Fant ingen rute til $PROBE. Er VPN-en tilkoblet?"
      if ! is_tunnel "$VPN_IF"; then
        WARN="$PROBE nås via $VPN_IF, som ikke ser ut som en VPN-tunnel. Er VPN-en tilkoblet?"
      fi
      VPN_IFS="$VPN_IF"
      ;;
    vpn)
      PROBE=1.1.1.1
      VPN_IFS=$(tunnels_with_ipv4 | paste -sd, - || true)
      [[ -n $VPN_IFS ]] || die "Fant ingen VPN-tunnel. Er VPN-en tilkoblet?"
      if [[ $FULL_TUNNEL -eq 1 ]]; then VPN_IF="$inet_if"; else VPN_IF="${VPN_IFS%%,*}"; fi
      ;;
    plain)
      PROBE=1.1.1.1
      [[ $FULL_TUNNEL -eq 0 ]] \
        || die "VPN-en sender all internett-trafikk gjennom tunnelen ($inet_if). Koble fra VPN-en, eller velg «Alt via VPN»."
      [[ -n $UPLINK_IF ]] || die "Fant ingen internettforbindelse på Macen."
      ;;
  esac

  # LAN-grensesnittet (der den andre enheten står)
  if [[ -z $LAN_IF ]]; then
    LAN_IF="${UPLINK_IF:-en0}"
  fi
  if [[ $MODE == resource && $LAN_IF == "$VPN_IF" ]]; then
    die "$PROBE nås via $VPN_IF, som er det samme nettverkskortet som lokalnettet, ikke VPN-en. Er VPN-en tilkoblet?"
  fi
  ! is_tunnel "$LAN_IF" || die "$LAN_IF er en tunnel, ikke et lokalnett. Velg riktig nettverkskort."
  LAN_IP=$(ipconfig getifaddr "$LAN_IF" 2>/dev/null || true)
  [[ -n $LAN_IP ]] || die "Fant ingen IP-adresse på $LAN_IF. Velg riktig nettverkskort."
  LAN_MASK=$(ipconfig getoption "$LAN_IF" subnet_mask 2>/dev/null || true)

  if [[ -n $VPN_IF ]]; then
    MTU=$(iface_mtu "$VPN_IF")
    MSS=$(( MTU - 40 ))
  fi
  if [[ $MODE == vpn ]]; then
    VPN_DNS=$(scutil --dns 2>/dev/null | awk '/nameserver\[0\]/{print $3; exit}' || true)
  fi
}

print_kv() {
  printf 'MODE=%s\nTARGET=%s\nVPN_IF=%s\nVPN_IFS=%s\nFULL_TUNNEL=%s\nUPLINK_IF=%s\nROUTER=%s\n' \
    "$MODE" "$TARGET" "$VPN_IF" "$VPN_IFS" "$FULL_TUNNEL" "$UPLINK_IF" "$ROUTER"
  printf 'LAN_IF=%s\nLAN_IP=%s\nLAN_MASK=%s\nMTU=%s\nMSS=%s\nVPN_DNS=%s\n' \
    "$LAN_IF" "$LAN_IP" "$LAN_MASK" "$MTU" "$MSS" "$VPN_DNS"
}

# Lager pf-reglene for valgt modus
pf_rules() {
  local scrubs="" nats="" t
  if [[ $MODE == resource || $MODE == vpn ]]; then
    for t in ${VPN_IFS//,/ }; do
      scrubs+="scrub on $t all max-mss $(( $(iface_mtu "$t") - 40 ))"$'\n'
      nats+="nat on $t from ($LAN_IF:network) to any -> ($t)"$'\n'
    done
  fi
  if [[ ($MODE == vpn || $MODE == plain) && -n $UPLINK_IF ]]; then
    # Ikke oversett trafikk innad på lokalnettet eller Macens egen trafikk
    nats+="no nat on $UPLINK_IF from ($LAN_IF:network) to ($LAN_IF:network)"$'\n'
    nats+="no nat on $UPLINK_IF from ($UPLINK_IF) to any"$'\n'
    nats+="nat on $UPLINK_IF from ($LAN_IF:network) to any -> ($UPLINK_IF)"$'\n'
  fi
  printf '%s%s' "$scrubs" "$nats"
}

start() {
  need_root
  [[ ! -f $STATE ]] || die "Gatewayen er allerede startet. Stopp den først."
  detect "$@"
  [[ -z $WARN ]] || echo "Advarsel: $WARN"

  # Slå på IP-forwarding (husk gammel verdi)
  local old_fwd old_redirect="" token
  old_fwd=$(sysctl -n net.inet.ip.forwarding)
  sysctl -w net.inet.ip.forwarding=1 >/dev/null

  # Når trafikk går inn og ut av samme kort, ville Macen ellers sendt ICMP-redirect
  # og bedt den andre enheten gå rett til ruteren.
  if [[ $MODE != resource && $UPLINK_IF == "$LAN_IF" ]]; then
    old_redirect=$(sysctl -n net.inet.ip.redirect)
    sysctl -w net.inet.ip.redirect=0 >/dev/null
  fi

  if ! pf_rules | pfctl -q -a "$ANCHOR" -f -; then
    sysctl -w net.inet.ip.forwarding="$old_fwd" >/dev/null
    [[ -z $old_redirect ]] || sysctl -w net.inet.ip.redirect="$old_redirect" >/dev/null
    die "Klarte ikke å laste pf-reglene."
  fi

  # Slå på pf med referanse-token (slik at vi ikke slår av pf for andre ved stop)
  token=$(pfctl -E 2>&1 | awk '/Token/{print $NF}' || true)

  { print_kv
    printf 'OLD_FWD=%s\nOLD_REDIRECT=%s\nTOKEN=%s\nSTARTED=%s\n' "$old_fwd" "$old_redirect" "$token" "$(date +%s)"
  } > "$STATE"
  chmod 644 "$STATE"

  case "$MODE" in
    resource) print_resource_help ;;
    vpn|plain) print_gateway_help ;;
  esac
}

print_resource_help() {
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

Gateway aktiv (én ressurs via VPN).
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

print_gateway_help() {
  local title dns route_info
  if [[ $MODE == vpn ]]; then
    title="alt via VPN"
    dns="${VPN_DNS:-<VPN-ens DNS, se 'scutil --dns'>}"
    if [[ $FULL_TUNNEL -eq 1 ]]; then
      route_info="VPN-en er full-tunnel: all trafikk går gjennom $VPN_IF."
    else
      route_info="VPN-en er split-tunnel: det VPN-en ruter går gjennom ${VPN_IFS//,/, }, resten går ut på vanlig internett via ${UPLINK_IF:-?}."
    fi
  else
    title="ren gateway, uten VPN"
    dns="${ROUTER:-samme som før} (eller f.eks. 1.1.1.1)"
    route_info="All trafikk går ut på vanlig internett via $UPLINK_IF."
  fi

  cat <<EOF

Gateway aktiv ($title).
  $route_info
  LAN-grensesnitt : $LAN_IF ($LAN_IP)

Sett opp den ANDRE enheten manuelt (statisk IP) med:
  Gateway (ruter) : $LAN_IP
  Nettmaske       : ${LAN_MASK:-samme som lokalnettet}
  DNS             : $dns
EOF
  if [[ $MODE == vpn ]]; then
    cat <<EOF
  Slå av IPv6 på enheten, ellers kan IPv6-trafikk gå utenom VPN-en.

OBS: Hvis VPN-en kobler fra, går trafikken fra enheten ut på vanlig internett.
EOF
  fi
  echo "Stopp med: sudo $0 stop"
}

stop() {
  need_root
  [[ -f $STATE ]] || die "Gatewayen er ikke startet."
  local old_fwd old_redirect token
  old_fwd=$(state_get OLD_FWD)
  old_redirect=$(state_get OLD_REDIRECT)
  token=$(state_get TOKEN)
  pfctl -q -a "$ANCHOR" -F all 2>/dev/null || true
  if [[ -n $token ]]; then
    pfctl -q -X "$token" 2>/dev/null || true
  fi
  sysctl -w net.inet.ip.forwarding="${old_fwd:-0}" >/dev/null
  if [[ -n $old_redirect ]]; then
    sysctl -w net.inet.ip.redirect="$old_redirect" >/dev/null
  fi
  rm -f "$STATE"
  echo "Gateway stoppet. Forwarding satt tilbake til ${old_fwd:-0}, pf-regler fjernet."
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
    echo "Bruk: sudo $0 {start <ressurs-IP/subnett|full|plain> [LAN-if] | stop | status | detect <...> [LAN-if]}"
    exit 1 ;;
esac
