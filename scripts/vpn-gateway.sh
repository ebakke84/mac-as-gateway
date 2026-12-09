#!/bin/bash
# vpn-gateway.sh — gjør Macen til en midlertidig gateway for andre enheter.
#
# Bruk:
#   sudo ./vpn-gateway.sh start <ressurs-IP/subnett> [LAN-grensesnitt]   # én ressurs via VPN
#   sudo ./vpn-gateway.sh start full  [LAN-grensesnitt] [DHCP-valg]      # alt via VPN
#   sudo ./vpn-gateway.sh start plain [LAN-grensesnitt] [DHCP-valg]      # ren gateway, uten VPN
#   sudo ./vpn-gateway.sh stop
#        ./vpn-gateway.sh status
#        ./vpn-gateway.sh detect <samme argumenter som start>
#
# DHCP-valg (bare for full/plain; LAN-grensesnittet må da være kabelporten, f.eks. en5):
#   --dhcp <Mac-IP>     Macen får denne adressen på kabelporten (/24) og deler ut
#                       adresser .100–.200 i samme nett (eller .10–.99 hvis Macen er i det området)
#   --dns <ip[,ip]>     DNS-server(e) til klientene (standard: VPN-ens DNS / ruteren / 1.1.1.1)
#   --unifi <ip>        Option 43 for UniFi: peker enhetene til UniFi-kontrolleren på <ip>
#   --opt43 <hex>       Option 43 som rå hex (f.eks. 0104c0a8010a)
#
# Eksempel:
#   sudo ./vpn-gateway.sh start 10.20.30.40
#   sudo ./vpn-gateway.sh start plain en5 --dhcp 192.168.50.1 --unifi 10.0.0.5
#
# Moduser:
#   ressurs  Bare trafikk til én IP/ett subnett går via Macen og inn i VPN-en.
#   full     Andre enheter bruker Macen som gateway. Trafikken følger Macens ruting:
#            det VPN-en ruter, går gjennom VPN-en; resten (split-tunnel) går ut på internett.
#   plain    Andre enheter bruker Macen som gateway, og alt går ut på vanlig internett.
#
# "detect" endrer ingenting og krever ikke sudo. Den skriver ut hva "start"
# ville brukt, som KEY=VALUE-linjer (brukes av Mac as Gateway-appen).

set -euo pipefail
# Bare systemets egne verktøy – scriptet kjører som root
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

ANCHOR="com.apple/250.VpnGateway"   # lastes via nat-/scrub-anchor "com.apple/*" i standard /etc/pf.conf
STATE="/var/run/vpn-gateway.state"
BOOTPD_PLIST="/var/run/vpn-gateway-bootpd.plist"
BOOTPD_LOG="/var/log/vpn-gateway-bootpd.log"
LEASES="/var/db/dhcpd_leases"

die() { echo "Feil: $*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "Kjør scriptet med sudo."; }
state_get() { { sed -n "s/^$1=//p" "$STATE" 2>/dev/null || true; } | head -n1; }
is_tunnel() { [[ $1 == utun* || $1 == ppp* || $1 == ipsec* ]]; }
is_ipv4() {
  [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  local o; for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}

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

ip_to_hex() { local IFS=.; set -- $1; printf '%02x%02x%02x%02x' $((10#$1)) $((10#$2)) $((10#$3)) $((10#$4)); }

# VPN-tunneler som har en IPv4-adresse (systemets egne utun0-3 har bare IPv6)
tunnels_with_ipv4() {
  local i
  for i in $(ifconfig -l 2>/dev/null || true); do
    is_tunnel "$i" || continue
    if ifconfig "$i" 2>/dev/null | grep -q 'inet '; then echo "$i"; fi
  done
}

# DNS-serveren VPN-en har satt opp: første IPv4-navnetjener i en resolver som er
# knyttet til en tunnel. Faller tilbake til første IPv4-navnetjener i det hele tatt.
vpn_dns() {
  { scutil --dns 2>/dev/null || true; } | awk '
    function flush() { if (ns != "" && ifc ~ /^(utun|ppp|ipsec)/) { print ns; found = 1; exit } }
    /^resolver #/ { flush(); ns = ""; ifc = "" }
    /nameserver\[[0-9]+\]/ {
      if ($3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { if (ns == "") ns = $3; if (first == "") first = $3 }
    }
    /if_index/ { if (match($0, /\([^)]*\)/)) ifc = substr($0, RSTART + 1, RLENGTH - 2) }
    END { if (!found) { flush(); if (!found && first != "") print first } }
  ' || true
}

# Første default-rute som ikke går via en tunnel: "<grensesnitt> <ruter>"
physical_default() {
  { netstat -rn -f inet 2>/dev/null || true; } | awk '$1=="default"{print $4, $2}' \
    | while read -r i gw; do
        if ! is_tunnel "$i"; then echo "$i $gw"; break; fi
      done || true
}

# Leser argumentene etter "start"/"detect" inn i globale variabler
parse_args() {
  TARGET="${1:-}"; [[ $# -gt 0 ]] && shift
  LAN_IF=""
  DHCP_IP=""; DHCP_DNS=""; OPT43=""; UNIFI=""
  if [[ $# -gt 0 && $1 != --* ]]; then LAN_IF="$1"; shift; fi
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dhcp)  DHCP_IP="${2:-}"; shift 2 || die "--dhcp mangler adresse" ;;
      --dns)   DHCP_DNS="${2:-}"; shift 2 || die "--dns mangler adresse" ;;
      --unifi) UNIFI="${2:-}"; shift 2 || die "--unifi mangler adresse" ;;
      --opt43) OPT43="${2:-}"; shift 2 || die "--opt43 mangler verdi" ;;
      *) die "Ukjent valg: $1" ;;
    esac
  done
}

# Fyller globale variabler:
#   MODE TARGET PROBE VPN_IF VPN_IFS FULL_TUNNEL UPLINK_IF ROUTER
#   LAN_IF LAN_IP LAN_MASK MTU MSS VPN_DNS WARN
#   DHCP_IP DHCP_NET DHCP_START DHCP_END DHCP_DNS OPT43
detect() {
  parse_args "$@"
  WARN=""
  VPN_IF=""; VPN_IFS=""; VPN_DNS=""; MTU=""; MSS=""
  DHCP_NET=""; DHCP_START=""; DHCP_END=""; UNIFI_VIA=""; LAN_MEDIA=""
  [[ -n $TARGET ]] || die "Oppgi ressurs-IP/subnett, 'full' eller 'plain'."

  case "$TARGET" in
    full|vpn) MODE=vpn;   TARGET=full ;;
    plain)    MODE=plain ;;
    *)
      MODE=resource
      local t_ip="${TARGET%%/*}" t_pre=""
      [[ $TARGET == */* ]] && t_pre="${TARGET#*/}"
      is_ipv4 "$t_ip" || die "Ugyldig IP-adresse eller subnett: $TARGET"
      if [[ -n $t_pre ]]; then
        [[ $t_pre =~ ^[0-9]{1,2}$ ]] && (( 10#$t_pre >= 1 && 10#$t_pre <= 32 )) \
          || die "Ugyldig subnett-prefiks i $TARGET (må være /1–/32)."
      fi
      ;;
  esac
  [[ -z $DHCP_IP || $MODE != resource ]] \
    || die "DHCP-server kan bare brukes med «Alt via VPN» eller «Ren gateway»."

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

  if [[ -n $VPN_IF ]]; then
    MTU=$(iface_mtu "$VPN_IF")
    MSS=$(( MTU - 40 ))
  fi
  if [[ $MODE == vpn ]]; then
    VPN_DNS=$(vpn_dns)
  fi

  if [[ -n $DHCP_IP ]]; then
    detect_dhcp
  else
    # LAN-grensesnittet (der den andre enheten står)
    [[ -n $LAN_IF ]] || LAN_IF="${UPLINK_IF:-en0}"
    if [[ $MODE == resource && $LAN_IF == "$VPN_IF" ]]; then
      die "$PROBE nås via $VPN_IF, som er det samme nettverkskortet som lokalnettet, ikke VPN-en. Er VPN-en tilkoblet?"
    fi
    ! is_tunnel "$LAN_IF" || die "$LAN_IF er en tunnel, ikke et lokalnett. Velg riktig nettverkskort."
    LAN_IP=$(ipconfig getifaddr "$LAN_IF" 2>/dev/null || true)
    [[ -n $LAN_IP ]] || die "Fant ingen IP-adresse på $LAN_IF. Velg riktig nettverkskort."
    LAN_MASK=$(ipconfig getoption "$LAN_IF" subnet_mask 2>/dev/null || true)
  fi
}

detect_dhcp() {
  [[ -n $LAN_IF ]] || die "Velg hvilken kabelport DHCP-serveren skal kjøre på."
  ! is_tunnel "$LAN_IF" || die "$LAN_IF er en tunnel, ikke en kabelport."
  ifconfig "$LAN_IF" >/dev/null 2>&1 || die "Fant ikke nettverkskortet $LAN_IF. Er adapteren koblet til?"
  [[ $LAN_IF != "$UPLINK_IF" ]] \
    || die "$LAN_IF er Macens internettforbindelse. DHCP-serveren må kjøre på en annen port enn den Macen selv bruker for å nå internett."
  is_ipv4 "$DHCP_IP" || die "Ugyldig adresse for Macen på kabelporten: $DHCP_IP"

  local base="${DHCP_IP%.*}" last="${DHCP_IP##*.}" up_ip
  (( last >= 1 && last <= 254 )) || die "Macens adresse på kabelporten må slutte på 1–254."
  DHCP_NET="$base.0"
  if (( last >= 100 && last <= 200 )); then DHCP_START="$base.10"; DHCP_END="$base.99"
  else DHCP_START="$base.100"; DHCP_END="$base.200"; fi

  # Kabelnettet må ikke kollidere med nett Macen allerede når: lokalnettet (også om
  # det er større enn /24) eller nett VPN-en ruter. Bred VPN-ruting (0/1, 128/1)
  # teller ikke – den dekker «alt» og overstyres med vilje av det lokale /24-nettet.
  local rget r_dest r_mask r_if
  rget=$(route -n get "$DHCP_IP" 2>/dev/null || true)
  r_dest=$(awk '/destination:/{print $2}' <<<"$rget")
  r_mask=$(awk '/mask:/{print $2}' <<<"$rget")
  r_if=$(awk '/interface:/{print $2}' <<<"$rget")
  if [[ -n $r_dest && $r_dest != default && $r_if != "$LAN_IF" && $r_if != lo0 \
        && ${r_mask%%.*} == 255 ]]; then
    local suggest=192.168.50.1
    [[ $base != 192.168.50 ]] || suggest=172.16.50.1
    die "$base.0/24 kolliderer med et nett Macen allerede når via $r_if ($r_dest/$r_mask). Velg et annet nett, f.eks. $suggest."
  fi
  if [[ -n $UPLINK_IF ]]; then
    up_ip=$(ipconfig getifaddr "$UPLINK_IF" 2>/dev/null || true)
    [[ -z $up_ip || ${up_ip%.*} != "$base" ]] \
      || die "$base.0/24 er det samme nettet som Macen bruker på $UPLINK_IF. Velg et annet, f.eks. 192.168.50.1."
  fi

  # Sitter det kabel i porten? (bare til informasjon)
  LAN_MEDIA=$(ifconfig "$LAN_IF" 2>/dev/null | awk '/status:/{print $2; exit}' || true)

  # Ikke start oppå Internettdeling eller en annen DHCP-server. En gjenglemt
  # DHCP-server fra oss selv (f.eks. etter krasj) stoppes i stedet av "start".
  if [[ ! -f $STATE ]] && pgrep -x bootpd >/dev/null 2>&1; then
    if stale_bootpd_pids | grep -q .; then
      WARN="En gjenglemt DHCP-server fra en tidligere kjøring stoppes når gatewayen startes."
    else
      die "En DHCP-server kjører allerede på Macen (f.eks. Internettdeling). Slå den av først."
    fi
  fi

  LAN_IP="$DHCP_IP"
  LAN_MASK="255.255.255.0"

  if [[ -z $DHCP_DNS ]]; then
    if [[ $MODE == vpn && -n $VPN_DNS ]]; then DHCP_DNS="$VPN_DNS"
    elif [[ $MODE == plain && -n $ROUTER ]] && is_ipv4 "$ROUTER"; then DHCP_DNS="$ROUTER"
    else DHCP_DNS="1.1.1.1"; fi
  fi
  local d n=0
  for d in ${DHCP_DNS//,/ }; do is_ipv4 "$d" || die "Ugyldig DNS-adresse: $d"; n=$((n + 1)); done
  (( n > 0 )) || die "Oppgi minst én DNS-adresse (eller la feltet stå tomt for automatisk)."
  DHCP_DNS=$(tr -s ',' <<<"$DHCP_DNS" | sed 's/^,//; s/,$//')

  [[ -z $UNIFI || -z $OPT43 ]] || die "Bruk enten --unifi eller --opt43, ikke begge."
  if [[ -n $UNIFI ]]; then
    is_ipv4 "$UNIFI" || die "Ugyldig adresse for UniFi-kontrolleren: $UNIFI"
    OPT43="0104$(ip_to_hex "$UNIFI")"
    # Hvilken vei når klientene kontrolleren? (bare til informasjon)
    UNIFI_VIA=$(route_iface "$UNIFI")
  fi
  if [[ -n $OPT43 ]]; then
    OPT43=$(echo "$OPT43" | tr -d ' :.-' | tr 'A-F' 'a-f')
    [[ $OPT43 =~ ^([0-9a-f]{2})+$ ]] || die "Option 43 må være hex med et helt antall byte, f.eks. 0104c0a8010a."
    (( ${#OPT43} <= 510 )) || die "Option 43 er for lang (maks 255 byte)."
  fi
}

print_kv() {
  printf 'MODE=%s\nTARGET=%s\nVPN_IF=%s\nVPN_IFS=%s\nFULL_TUNNEL=%s\nUPLINK_IF=%s\nROUTER=%s\n' \
    "$MODE" "$TARGET" "$VPN_IF" "$VPN_IFS" "$FULL_TUNNEL" "$UPLINK_IF" "$ROUTER"
  printf 'LAN_IF=%s\nLAN_IP=%s\nLAN_MASK=%s\nMTU=%s\nMSS=%s\nVPN_DNS=%s\n' \
    "$LAN_IF" "$LAN_IP" "$LAN_MASK" "$MTU" "$MSS" "$VPN_DNS"
  printf 'DHCP=%s\nDHCP_IP=%s\nDHCP_START=%s\nDHCP_END=%s\nDHCP_DNS=%s\nOPT43=%s\nUNIFI=%s\n' \
    "$([[ -n $DHCP_IP ]] && echo 1 || echo 0)" "$DHCP_IP" "$DHCP_START" "$DHCP_END" "$DHCP_DNS" "$OPT43" "$UNIFI"
  printf 'UNIFI_VIA=%s\nLAN_MEDIA=%s\nKILL_SWITCH=%s\n' \
    "$UNIFI_VIA" "$LAN_MEDIA" "$(kill_switch_active && echo 1 || echo 0)"
}

# Lager pf-reglene for valgt modus
#
# Kill switch: med «Alt via VPN» og en full-tunnel-VPN skal ingenting fra klientene
# gå ut på vanlig internett. Det blir bare NAT ut på opplinken til nettet Macen selv
# står på (som VPN-klienters «local LAN access»), og en block-regel stopper resten.
# Faller VPN-en ut, blokkeres trafikken i stedet for å lekke.
pf_rules() {
  local scrubs="" nats="" filters="" t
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
    if [[ $MODE == vpn && ${FULL_TUNNEL:-0} == 1 ]]; then
      nats+="nat on $UPLINK_IF from ($LAN_IF:network) to ($UPLINK_IF:network) -> ($UPLINK_IF)"$'\n'
      filters+="pass out quick on $UPLINK_IF from ($UPLINK_IF) to any no state"$'\n'
      filters+="block drop out quick on $UPLINK_IF from ($LAN_IF:network) to ! ($LAN_IF:network)"$'\n'
    else
      nats+="nat on $UPLINK_IF from ($LAN_IF:network) to any -> ($UPLINK_IF)"$'\n'
    fi
  fi
  printf '%s%s%s' "$scrubs" "$nats" "$filters"
}

# KILL_SWITCH=1 når pf_rules blokkerer klienttrafikk ut på vanlig internett
kill_switch_active() { [[ $MODE == vpn && ${FULL_TUNNEL:-0} == 1 && -n $UPLINK_IF ]]; }

# ---------- DHCP ----------

bootpd_plist() {
  local dns_xml="" d opt43_xml=""
  for d in ${DHCP_DNS//,/ }; do dns_xml+="				<string>$d</string>"$'\n'; done
  if [[ -n $OPT43 ]]; then
    opt43_xml="			<key>dhcp_option_43</key>
			<data>$(printf '%s' "$OPT43" | xxd -r -p | base64)</data>"
  fi
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>bootp_enabled</key>
	<false/>
	<key>relay_enabled</key>
	<false/>
	<key>dhcp_enabled</key>
	<array>
		<string>$LAN_IF</string>
	</array>
	<key>detect_other_dhcp_server</key>
	<array>
		<string>$LAN_IF</string>
	</array>
	<key>Subnets</key>
	<array>
		<dict>
			<key>name</key>
			<string>vpn-gateway $LAN_IF</string>
			<key>net_address</key>
			<string>$DHCP_NET</string>
			<key>net_mask</key>
			<string>255.255.255.0</string>
			<key>net_range</key>
			<array>
				<string>$DHCP_START</string>
				<string>$DHCP_END</string>
			</array>
			<key>allocate</key>
			<true/>
			<key>lease_min</key>
			<integer>3600</integer>
			<key>lease_max</key>
			<integer>3600</integer>
			<key>dhcp_router</key>
			<string>$DHCP_IP</string>
			<key>dhcp_domain_name_server</key>
			<array>
$dns_xml			</array>
$opt43_xml
		</dict>
	</array>
</dict>
</plist>
EOF
}

# Gir kabelporten fast adresse. Husker gammel innstilling i OLD_IF_*.
configure_lan_if() {
  OLD_IF_METHOD=$(ipconfig getsummary "$LAN_IF" 2>/dev/null | awk -F' : ' '/ConfigMethod/{print $2; exit}' || true)
  OLD_IF_ADDR=$(ipconfig getifaddr "$LAN_IF" 2>/dev/null || true)
  OLD_IF_MASK=$(ipconfig getoption "$LAN_IF" subnet_mask 2>/dev/null || true)

  IF_CONFIGURED=1   # fra nå av må porten settes tilbake hvis noe feiler
  ifconfig "$LAN_IF" up 2>/dev/null || true
  ipconfig set "$LAN_IF" MANUAL "$DHCP_IP" 255.255.255.0 2>/dev/null || true
  local i
  for i in 1 2 3 4 5 6; do
    ifconfig "$LAN_IF" | grep -q "inet $DHCP_IP " && return 0
    sleep 0.5
  done
  # Uten kabel tilkoblet kan ipconfig vente med adressen; sett den direkte
  ifconfig "$LAN_IF" inet "$DHCP_IP" netmask 255.255.255.0 alias
  ifconfig "$LAN_IF" | grep -q "inet $DHCP_IP " || die "Klarte ikke å gi $LAN_IF adressen $DHCP_IP."
}

restore_lan_if() {
  local ifc=$1 ip=$2 method=$3 addr=$4 mask=$5
  [[ -n $ifc ]] || return 0
  ifconfig "$ifc" inet "$ip" -alias 2>/dev/null || true
  if [[ $method == Manual* && -n $addr && $addr != "$ip" ]]; then
    ipconfig set "$ifc" MANUAL "$addr" "${mask:-255.255.255.0}" 2>/dev/null || true
  else
    ipconfig set "$ifc" DHCP 2>/dev/null || true
  fi
}

start_bootpd() {
  bootpd_plist > "$BOOTPD_PLIST"
  plutil -lint "$BOOTPD_PLIST" >/dev/null || die "Ugyldig DHCP-konfigurasjon."
  # NB: ikke -D – det ville slått på DHCP på alle nettverkskort. dhcp_enabled i
  # plist-en begrenser serveren til kabelporten.
  nohup /usr/libexec/bootpd -d -v -f "$BOOTPD_PLIST" >"$BOOTPD_LOG" 2>&1 </dev/null &
  BOOTPD_PID=$!
  sleep 1
  kill -0 "$BOOTPD_PID" 2>/dev/null || { tail -n 5 "$BOOTPD_LOG" >&2 || true; return 1; }
}

# bootpd-prosesser som bruker vår konfigurasjonsfil
stale_bootpd_pids() {
  { ps -axo pid=,args= 2>/dev/null || true; } \
    | awk -v f="$BOOTPD_PLIST" '$2 == "/usr/libexec/bootpd" && index($0, f) {print $1}'
}

stop_bootpd() {
  local pid=$1 i
  if [[ -n $pid ]] && [[ $(ps -p "$pid" -o comm= 2>/dev/null || true) == *bootpd ]]; then
    kill "$pid" 2>/dev/null || true
    # Vent til den faktisk er borte, så port 67 er ledig ved en rask ny start
    for i in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.3
    done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$BOOTPD_PLIST"
}

# ---------- start / stop / status ----------

# Setter tilbake alt "start" rakk å endre. Kjøres automatisk hvis start feiler
# underveis (også ved uventede feil), så Macen aldri blir stående halvveis konfigurert.
rollback() {
  set +e
  if [[ -n ${OLD_FWD:-} ]]; then sysctl -w net.inet.ip.forwarding="$OLD_FWD" >/dev/null; fi
  if [[ -n ${OLD_REDIRECT:-} ]]; then sysctl -w net.inet.ip.redirect="$OLD_REDIRECT" >/dev/null; fi
  pfctl -q -a "$ANCHOR" -F all 2>/dev/null
  if [[ -n ${TOKEN:-} ]]; then pfctl -q -X "$TOKEN" 2>/dev/null; fi
  stop_bootpd "${BOOTPD_PID:-}"
  if [[ ${IF_CONFIGURED:-0} == 1 ]]; then
    restore_lan_if "$LAN_IF" "$DHCP_IP" "$OLD_IF_METHOD" "$OLD_IF_ADDR" "$OLD_IF_MASK"
  fi
  rm -f "$STATE"
}

on_start_exit() {
  local rc=$?
  if [[ ${START_DONE:-0} != 1 ]]; then
    rollback
    echo "Ingenting er endret; Macens nettverksinnstillinger er satt tilbake." >&2
  fi
  exit "$rc"
}

start() {
  need_root
  [[ ! -f $STATE ]] || die "Gatewayen er allerede startet. Stopp den først."
  detect "$@"
  [[ -z $WARN ]] || echo "Advarsel: $WARN"

  OLD_FWD=""; OLD_REDIRECT=""; TOKEN=""; BOOTPD_PID=""
  OLD_IF_METHOD=""; OLD_IF_ADDR=""; OLD_IF_MASK=""; IF_CONFIGURED=0
  START_DONE=0
  trap on_start_exit EXIT

  # Gjenglemt DHCP-server fra en tidligere kjøring (f.eks. etter krasj)
  local pid
  for pid in $(stale_bootpd_pids); do stop_bootpd "$pid"; done

  if [[ -n $DHCP_IP ]]; then
    configure_lan_if
  fi

  # Slå på IP-forwarding (husk gammel verdi)
  OLD_FWD=$(sysctl -n net.inet.ip.forwarding)
  sysctl -w net.inet.ip.forwarding=1 >/dev/null

  # Når trafikk går inn og ut av samme kort, ville Macen ellers sendt ICMP-redirect
  # og bedt den andre enheten gå rett til ruteren.
  if [[ $MODE != resource && $UPLINK_IF == "$LAN_IF" ]]; then
    OLD_REDIRECT=$(sysctl -n net.inet.ip.redirect)
    sysctl -w net.inet.ip.redirect=0 >/dev/null
  fi

  pf_rules | pfctl -q -a "$ANCHOR" -f - || die "Klarte ikke å laste pf-reglene."

  if [[ -n $DHCP_IP ]]; then
    start_bootpd || die "Klarte ikke å starte DHCP-serveren (se $BOOTPD_LOG)."
  fi

  # Slå på pf med referanse-token (slik at vi ikke slår av pf for andre ved stop)
  TOKEN=$(pfctl -E 2>&1 | awk '/Token/{print $NF}' || true)

  { print_kv
    printf 'OLD_FWD=%s\nOLD_REDIRECT=%s\nTOKEN=%s\nSTARTED=%s\n' "$OLD_FWD" "$OLD_REDIRECT" "$TOKEN" "$(date +%s)"
    printf 'BOOTPD_PID=%s\nOLD_IF_METHOD=%s\nOLD_IF_ADDR=%s\nOLD_IF_MASK=%s\n' \
      "$BOOTPD_PID" "$OLD_IF_METHOD" "$OLD_IF_ADDR" "$OLD_IF_MASK"
  } > "$STATE"
  chmod 644 "$STATE"
  START_DONE=1
  trap - EXIT

  case "$MODE" in
    resource) print_resource_help ;;
    vpn|plain) if [[ -n $DHCP_IP ]]; then print_dhcp_help; else print_gateway_help; fi ;;
  esac
}

route_info() {
  if [[ $MODE == vpn ]]; then
    if [[ $FULL_TUNNEL -eq 1 ]]; then
      echo "VPN-en er full-tunnel: all trafikk går gjennom $VPN_IF."
    else
      echo "VPN-en er split-tunnel: det VPN-en ruter går gjennom ${VPN_IFS//,/, }, resten går ut på vanlig internett via ${UPLINK_IF:-?}."
    fi
  else
    echo "All trafikk går ut på vanlig internett via $UPLINK_IF."
  fi
}

leak_note() {
  if kill_switch_active; then
    echo "Kill switch: faller VPN-en ut, blokkeres trafikken fra klientene i stedet for å gå ut på vanlig internett."
  else
    echo "OBS: VPN-en er split-tunnel, så trafikk VPN-en ikke ruter går ut på vanlig internett. Faller VPN-en ut, går all trafikk ut der."
  fi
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
  local title dns
  if [[ $MODE == vpn ]]; then
    title="alt via VPN"
    dns="${VPN_DNS:-<VPN-ens DNS, se 'scutil --dns'>}"
  else
    title="ren gateway, uten VPN"
    if is_ipv4 "${ROUTER:-}"; then dns="$ROUTER (eller f.eks. 1.1.1.1)"; else dns="1.1.1.1"; fi
  fi

  cat <<EOF

Gateway aktiv ($title).
  $(route_info)
  LAN-grensesnitt : $LAN_IF ($LAN_IP)

Sett opp den ANDRE enheten manuelt (statisk IP) med:
  Gateway (ruter) : $LAN_IP
  Nettmaske       : ${LAN_MASK:-samme som lokalnettet}
  DNS             : $dns
EOF
  if [[ $MODE == vpn ]]; then
    echo "  Slå av IPv6 på enheten, ellers kan IPv6-trafikk gå utenom VPN-en."
    echo
    leak_note
  fi
  echo "Stopp med: sudo $0 stop"
}

print_dhcp_help() {
  cat <<EOF

Gateway aktiv med DHCP-server på $LAN_IF ($([[ $MODE == vpn ]] && echo "alt via VPN" || echo "ren gateway")).
  $(route_info)

DHCP på $LAN_IF:
  Macens adresse  : $DHCP_IP/24 (gateway for klientene)
  Adresser        : $DHCP_START – $DHCP_END
  DNS             : ${DHCP_DNS//,/, }
  Option 43       : ${OPT43:-(ingen)}${UNIFI:+  (UniFi-kontroller $UNIFI, nås via ${UNIFI_VIA:-?})}
  Kabel           : ${LAN_MEDIA:-ukjent}

Koble enhetene til $LAN_IF; de får adresse automatisk.
$([[ $MODE == vpn ]] && leak_note)
Tildelte adresser: $LEASES
Stopp med: sudo $0 stop
EOF
}

stop() {
  need_root
  [[ -f $STATE ]] || die "Gatewayen er ikke startet."
  local old_fwd old_redirect token
  old_fwd=$(state_get OLD_FWD)
  old_redirect=$(state_get OLD_REDIRECT)
  token=$(state_get TOKEN)

  if [[ $(state_get DHCP) == 1 ]]; then
    stop_bootpd "$(state_get BOOTPD_PID)"
    restore_lan_if "$(state_get LAN_IF)" "$(state_get DHCP_IP)" \
      "$(state_get OLD_IF_METHOD)" "$(state_get OLD_IF_ADDR)" "$(state_get OLD_IF_MASK)"
  fi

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

# For tester: last bare funksjonene (VPN_GATEWAY_SOURCE_ONLY=1 source vpn-gateway.sh)
if [[ ${VPN_GATEWAY_SOURCE_ONLY:-0} == 1 ]]; then return 0 2>/dev/null || exit 0; fi

case "${1:-}" in
  start)  shift; start "$@" ;;
  stop)   stop ;;
  status) status ;;
  detect) shift; detect "$@"; print_kv; printf 'WARN=%s\n' "$WARN" ;;
  *)
    echo "Bruk: sudo $0 {start <ressurs-IP/subnett|full|plain> [LAN-if] [--dhcp IP --dns IP --unifi IP --opt43 HEX] | stop | status | detect <...>}"
    exit 1 ;;
esac
