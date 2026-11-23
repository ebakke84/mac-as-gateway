# Mac as Gateway

Gjør en Mac om til en midlertidig gateway, slik at en annen enhet på lokalnettet (f.eks. en PC) kan nå ressurser via klient-VPN-en som kjører på Macen.

```
PC  ──LAN──▶  Mac (en0)  ──NAT──▶  utunX (VPN)  ──▶  ressurs / internett
```

Det finnes to måter å bruke det på:

- **Appen Mac as Gateway**, med vinduer og knapper.
- **Scriptet `scripts/vpn-gateway.sh`** i Terminal. Appen bruker det samme scriptet.

Begge har to moduser:

- **Én ressurs:** bare trafikk til én IP-adresse eller ett subnett går via VPN-en.
- **Full tunnel:** all trafikk fra den andre enheten går via VPN-en.

## Installere appen

1. Last ned **[MacAsGateway.dmg](https://github.com/ebakke84/mac-as-gateway/releases/latest/download/MacAsGateway.dmg)** (siste bygg, se også [Releases](https://github.com/ebakke84/mac-as-gateway/releases)).
2. Åpne DMG-en og dra **Mac as Gateway** til **Programmer**.
3. **Første oppstart:** appen er ikke signert med et Apple-utviklersertifikat, så macOS blokkerer den først. Slik åpner du den:
   - Prøv å åpne appen, og trykk **Ferdig** eller **OK** i advarselen.
   - Gå til **Systeminnstillinger → Personvern og sikkerhet** og trykk **Åpne likevel** ved «Mac as Gateway».
   - Alternativt i Terminal: `xattr -dr com.apple.quarantine "/Applications/Mac as Gateway.app"`

Krever macOS 13 (Ventura) eller nyere. Appen fungerer på både Apple Silicon og Intel.

## Bruke appen

1. Koble til VPN-en på Macen.
2. Velg **Én ressurs** og skriv IP-adressen eller subnettet, f.eks. `10.20.30.40` eller `10.20.0.0/16`. Eller velg **Full tunnel**.
3. Appen sjekker med en gang om ressursen nås via VPN-en, og viser hvilken adresse Macen har på lokalnettet.
4. Trykk **Start gateway** og skriv inn administratorpassordet.
5. Appen viser hva du må gjøre på den andre enheten, med kommandoer for Windows, macOS og Linux som du kan kopiere.
6. Trykk **Stopp gateway** når du er ferdig.

Mens gatewayen kjører:

- **Hold Macen våken** (på som standard) hindrer at Macen går i dvale av seg selv. Lukker du lokket, går den likevel i dvale.
- Appen sjekker VPN-en hvert 5. sekund. Faller VPN-en ut eller kobler til på nytt, får du et rødt varsel med en **Stopp nå**-knapp.
- Gatewayen fortsetter å kjøre selv om du lukker appen. Åpne appen igjen for å se status eller stoppe den.

## Bruke scriptet i Terminal

```bash
chmod +x scripts/vpn-gateway.sh

sudo ./scripts/vpn-gateway.sh start 10.20.30.40          # én ressurs
sudo ./scripts/vpn-gateway.sh start 10.20.0.0/16 en0     # subnett og valgt LAN-kort
sudo ./scripts/vpn-gateway.sh start full                 # full tunnel

./scripts/vpn-gateway.sh status
./scripts/vpn-gateway.sh detect 10.20.30.40              # sjekk uten å endre noe
sudo ./scripts/vpn-gateway.sh stop
```

## Hvordan det fungerer

1. **Finner VPN-tunnelen.** `route -n get <ressurs>` viser hvilket grensesnitt ressursen nås via (typisk `utunX`). I full-tunnel-modus spør scriptet etter `1.1.1.1` i stedet for `default`, fordi mange VPN-klienter legger inn rutene `0/1` og `128/0` uten å bytte default-rute.
2. **Slår på IP-forwarding** (`net.inet.ip.forwarding=1`) og husker den gamle verdien.
3. **Legger inn regler i `pf`** i ankeret `com.apple/250.VpnGateway`:
   - NAT: trafikk fra lokalnettet som skal ut i VPN-en, får Macens VPN-adresse som avsender. VPN-serveren ser bare Macen, så ingenting må endres på VPN-siden.
   - MSS-clamping ut fra tunnelens MTU, slik at nettsider ikke «henger» fordi tunnelen tåler mindre pakker enn lokalnettet.
4. **Slår på `pf` med et referanse-token**, slik at `pf` ikke slås av for andre tjenester når gatewayen stoppes.

`stop` fjerner reglene, slipper tokenet og setter forwarding tilbake. Tilstanden lagres i `/var/run/vpn-gateway.state`.

## Oppsett på den andre enheten

### Én ressurs: legg til en rute

Behold ruteren som default gateway, og legg til en rute som sender bare trafikken til ressursen via Macen. Alt annet går som før. Appen viser de riktige kommandoene. I eksemplene under er `10.20.30.40` ressursen og `192.168.1.50` Macen.

**Windows** (ledetekst som administrator):

```
route add 10.20.30.40 mask 255.255.255.255 192.168.1.50
route add 10.20.0.0 mask 255.255.0.0 192.168.1.50        (subnett 10.20.0.0/16)
route delete 10.20.30.40
```

Ruten forsvinner ved omstart. Skriv `route -p add …` for at den skal bli værende.

**macOS:**

```bash
sudo route -n add -host 10.20.30.40 192.168.1.50
sudo route -n add -net 10.20.0.0/16 192.168.1.50
sudo route -n delete -host 10.20.30.40
```

**Linux:**

```bash
sudo ip route add 10.20.30.40 via 192.168.1.50
sudo ip route del 10.20.30.40
```

Å sette Macen som default gateway i denne modusen frarådes. Vanlig trafikk går da via Macen til ruteren uten NAT, og svarene kommer rett fra ruteren (asymmetrisk ruting). Bruk heller full tunnel hvis du vil sende all trafikk via Macen.

### Full tunnel: Macen som gateway

**Krav:** VPN-en på Macen må selv være full-tunnel, altså sende all internett-trafikk gjennom tunnelen. Appen og scriptet sjekker dette og stopper hvis det ikke stemmer.

Sett den andre enheten til manuelt (statisk) IP-oppsett:

| Innstilling | Verdi |
|---|---|
| IP-adresse | En ledig adresse på lokalnettet, f.eks. `192.168.1.60` |
| Nettmaske | Samme som lokalnettet, f.eks. `255.255.255.0` |
| Gateway (ruter) | Macens adresse, f.eks. `192.168.1.50` |
| DNS | VPN-ens DNS-server (vises i appen, eller med `scutil --dns`) |

- **Windows:** Innstillinger → Nettverk og Internett → adapteren → Rediger IP-tilordning → Manuell.
- **Slå av IPv6 på enheten.** Gatewayen håndterer bare IPv4, og med IPv6 på kan trafikk gå rett via ruteren og utenom VPN-en. På Windows: Kontrollpanel → Nettverkstilkoblinger → adapteren → Egenskaper → fjern haken for «Internet Protocol Version 6 (TCP/IPv6)».
- Når du er ferdig: stopp gatewayen og sett enheten tilbake til automatisk IP (DHCP).

Viktig om full tunnel:

- **Ingen kill switch.** Faller VPN-en ut, går trafikken fra enheten ut på vanlig internett via Macen. Appen varsler, men stopper ikke av seg selv. Er lekkasje kritisk, bruk VPN-klienten direkte på enheten.
- **Lavere hastighet.** All trafikk går via Macen. Kablet nettverk på Macen hjelper.
- **Nettilgangen avhenger av Macen.** Går Macen i dvale eller stoppes gatewayen, mister enheten nettet til du setter gatewayen tilbake.

## Feilsøking

- **Den andre enheten når ikke Macen.** Enkelte VPN-klienter (f.eks. Cisco Secure Client, GlobalProtect, Zscaler) har «local LAN access» av eller egne brannmurregler. Test med `ping <Mac-IP>` fra den andre enheten mens VPN-en er oppe.
- **Interne DNS-navn virker ikke.** Den andre enheten bruker ikke VPN-ens DNS. Bruk IP-adressen, legg navnet i `hosts`-filen, eller bruk VPN-ens DNS (full tunnel).
- **VPN-en koblet til på nytt.** Tunnelen kan få et nytt navn (`utun3` blir `utun5`). Stopp og start gatewayen på nytt.
- **Appen åpner ikke.** Se «Første oppstart» under Installere appen.
- **Sjekk regelverket.** Mange bedrifts-VPN-er har regler mot å dele tilgangen med andre enheter. Avklar med IT før du bruker dette mot en jobb-VPN.

## Bygge selv

På en Mac med Xcode eller Command Line Tools (`xcode-select --install`):

```bash
./build.sh            # gir build/Mac as Gateway.app og build/MacAsGateway.dmg
```

GitHub Actions bygger automatisk ved hver push til `main` og oppdaterer releasen «latest» med den nye DMG-en. En tag som `v0.2.0` lager i tillegg en egen versjons-release.

```
App/Sources/            SwiftUI-appen
App/Info.plist          App-metadata
App/AppIcon.png         Ikon (1024×1024)
scripts/vpn-gateway.sh  Scriptet som gjør jobben
build.sh                Bygger .app og .dmg
```
