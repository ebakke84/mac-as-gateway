# Mac as Gateway

Gjør en Mac om til en midlertidig gateway for en annen enhet på lokalnettet (f.eks. en PC), enten med trafikken gjennom klient-VPN-en på Macen eller som en ren gateway ut på vanlig internett.

```
PC  ──LAN──▶  Mac (en0)  ──NAT──▶  utunX (VPN)  ──▶  ressurs / internett
                         └─NAT──▶  en0 → ruter  ──▶  internett   (ren gateway / split-tunnel)
```

Det finnes to måter å bruke det på:

- **Appen Mac as Gateway**, med vinduer og knapper.
- **Scriptet `scripts/vpn-gateway.sh`** i Terminal. Appen bruker det samme scriptet.

Begge har tre moduser:

| Modus | Den andre enheten | Trafikken går |
|---|---|---|
| **Én ressurs via VPN** | Får en egen rute til ressursen | Bare trafikk til én IP/ett subnett går via Macen og inn i VPN-en |
| **Alt via VPN** | Bruker Macen som gateway | Gjennom VPN-en. Ved split-tunnel-VPN går det VPN-en ikke ruter ut på vanlig internett |
| **Ren gateway** | Bruker Macen som gateway | Ut på vanlig internett via Macen. VPN-en brukes ikke |

I de to siste modusene kan Macen også være **DHCP-server på kabelporten**, med option 43, f.eks. for å peke UniFi-enheter til kontrolleren. Se [DHCP-server på kabelporten](#dhcp-server-på-kabelporten).

## Installere appen

Krever macOS 13 (Ventura) eller nyere. Appen fungerer på både Apple Silicon og Intel.

Appen er ikke signert med et Apple-utviklersertifikat, så macOS blokkerer den til sperren er fjernet med `xattr`. Kommandoene under gjør dette for deg.

### Installere med Terminal (enklest)

Lim inn i Terminal:

```bash
curl -fL -o /tmp/MacAsGateway.dmg https://github.com/ebakke84/mac-as-gateway/releases/latest/download/MacAsGateway.dmg
hdiutil attach -nobrowse -quiet -mountpoint /tmp/macgw /tmp/MacAsGateway.dmg
cp -R "/tmp/macgw/Mac as Gateway.app" /Applications/
hdiutil detach -quiet /tmp/macgw
xattr -dr com.apple.quarantine "/Applications/Mac as Gateway.app"
open "/Applications/Mac as Gateway.app"
```

Kommandoene laster ned siste versjon, legger appen i **Programmer**, fjerner macOS-sperren og starter appen. Senere finner du den i Programmer eller via Spotlight (⌘ + mellomrom, «Mac as Gateway»).

### Installere manuelt

1. Last ned **[MacAsGateway.dmg](https://github.com/ebakke84/mac-as-gateway/releases/latest/download/MacAsGateway.dmg)** (se også [Releases](https://github.com/ebakke84/mac-as-gateway/releases)).
2. Åpne DMG-en og dra **Mac as Gateway** til **Programmer**.
3. Kjør dette i Terminal, ellers blokkerer macOS appen:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Mac as Gateway.app"
   open "/Applications/Mac as Gateway.app"
   ```

### Oppdatere til ny versjon

Kjører gatewayen, trykker du **Stopp gateway** i appen først. Lim deretter inn i Terminal:

```bash
osascript -e 'quit app "Mac as Gateway"' 2>/dev/null
curl -fL -o /tmp/MacAsGateway.dmg https://github.com/ebakke84/mac-as-gateway/releases/latest/download/MacAsGateway.dmg
hdiutil attach -nobrowse -quiet -mountpoint /tmp/macgw /tmp/MacAsGateway.dmg
rm -rf "/Applications/Mac as Gateway.app"
cp -R "/tmp/macgw/Mac as Gateway.app" /Applications/
hdiutil detach -quiet /tmp/macgw
xattr -dr com.apple.quarantine "/Applications/Mac as Gateway.app"
open "/Applications/Mac as Gateway.app"
```

Innstillingene dine blir med over. Hvilken versjon du har, ser du under **Mac as Gateway → Om Mac as Gateway** i menylinjen. Versjonen på GitHub står på [Releases](https://github.com/ebakke84/mac-as-gateway/releases).

### Avinstallere

Stopp gatewayen i appen først, og kjør deretter:

```bash
osascript -e 'quit app "Mac as Gateway"' 2>/dev/null
rm -rf "/Applications/Mac as Gateway.app"
defaults delete io.github.ebakke84.mac-as-gateway 2>/dev/null
```

## Bruke appen

1. Koble til VPN-en på Macen.
2. Velg modus. For **Én ressurs via VPN** skriver du IP-adressen eller subnettet, f.eks. `10.20.30.40` eller `10.20.0.0/16`.
3. Appen sjekker med en gang hvor trafikken vil gå (VPN-tunnel, full- eller split-tunnel, internettforbindelse) og viser hvilken adresse Macen har på lokalnettet.
4. Trykk **Start gateway** og skriv inn administratorpassordet.
5. Appen viser hva du må gjøre på den andre enheten, med kommandoer for Windows, macOS og Linux som du kan kopiere.
6. Trykk **Stopp gateway** når du er ferdig.

Mens gatewayen kjører:

- **Menylinje-ikon:** et nettverksikon i menylinjen viser at gatewayen kjører. Det blir til et varseltrekant ved problemer. Derfra kan du åpne vinduet eller stoppe gatewayen.
- **Lukker du vinduet**, fortsetter appen i menylinjen, med overvåking og «Hold Macen våken». Avslutter du appen helt (⌘Q eller «Avslutt» i menylinjen), fortsetter gatewayen å kjøre, men uten overvåking, og Macen kan sovne. Åpne appen igjen for å se status eller stoppe den.
- **Hold Macen våken** (på som standard, kan slås av og på mens gatewayen kjører) hindrer at Macen går i dvale av seg selv. Det virker bare så lenge appen kjører. Lukker du lokket, går Macen likevel i dvale.
- Appen sjekker VPN-en og DHCP-serveren hvert 5. sekund. Faller noe ut, får du et rødt varsel med en **Stopp nå**-knapp.

## Bruke scriptet i Terminal

```bash
chmod +x scripts/vpn-gateway.sh

sudo ./scripts/vpn-gateway.sh start 10.20.30.40          # én ressurs
sudo ./scripts/vpn-gateway.sh start 10.20.0.0/16 en0     # subnett og valgt LAN-kort
sudo ./scripts/vpn-gateway.sh start full                 # alt via VPN
sudo ./scripts/vpn-gateway.sh start plain                # ren gateway, uten VPN

# Ren gateway med DHCP på kabelporten en5 og option 43 til UniFi-kontrolleren 10.0.0.5
sudo ./scripts/vpn-gateway.sh start plain en5 --dhcp 192.168.50.1 --unifi 10.0.0.5
# Alt via VPN med DHCP, egen DNS og option 43 som rå hex
sudo ./scripts/vpn-gateway.sh start full en5 --dhcp 192.168.50.1 --dns 1.1.1.1 --opt43 0104c0a8010a

./scripts/vpn-gateway.sh status
./scripts/vpn-gateway.sh detect 10.20.30.40              # sjekk uten å endre noe
sudo ./scripts/vpn-gateway.sh stop
```

## Hvordan det fungerer

1. **Finner veien ut.** `route -n get <ressurs>` viser hvilken VPN-tunnel ressursen nås via (typisk `utunX`). For de to gateway-modusene finner scriptet alle VPN-tunneler med IPv4-adresse, Macens vanlige internettforbindelse (første default-rute som ikke er en tunnel), og om VPN-en er full-tunnel. Det siste sjekkes med `route -n get 1.1.1.1`, fordi mange VPN-klienter legger inn rutene `0/1` og `128/0` uten å bytte default-rute.
2. **Slår på IP-forwarding** (`net.inet.ip.forwarding=1`) og husker den gamle verdien. Går trafikken inn og ut på samme nettverkskort, slås ICMP-redirect av (`net.inet.ip.redirect=0`). Ellers ville Macen bedt den andre enheten gå rett til ruteren.
3. **Legger inn regler i `pf`** i ankeret `com.apple/250.VpnGateway`:
   - NAT inn i VPN-tunnelen(e): trafikken får Macens VPN-adresse som avsender. VPN-serveren ser bare Macen, så ingenting må endres på VPN-siden.
   - NAT ut på vanlig internett (ren gateway, og split-tunnel i «Alt via VPN»), slik at ruteren sender svarene tilbake via Macen.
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

Vil du sende all trafikk via Macen, bruk «Alt via VPN» eller «Ren gateway» i stedet for å sette Macen som gateway i denne modusen.

### Alt via VPN og Ren gateway: Macen som gateway

I begge disse modusene setter du den andre enheten til manuelt (statisk) IP-oppsett med Macen som gateway:

| Innstilling | Verdi |
|---|---|
| IP-adresse | En ledig adresse på lokalnettet, f.eks. `192.168.1.60` |
| Nettmaske | Samme som lokalnettet, f.eks. `255.255.255.0` |
| Gateway (ruter) | Macens adresse, f.eks. `192.168.1.50` |
| DNS | **Alt via VPN:** VPN-ens DNS-server (vises i appen, eller med `scutil --dns`). **Ren gateway:** ruterens adresse eller f.eks. `1.1.1.1` |

- **Windows:** Innstillinger → Nettverk og Internett → adapteren → Rediger IP-tilordning → Manuell.
- Når du er ferdig: stopp gatewayen og sett enheten tilbake til automatisk IP (DHCP).

**Alt via VPN** krever at VPN-en er tilkoblet. Med full-tunnel-VPN går all trafikk gjennom VPN-en. Med split-tunnel går det VPN-en ruter gjennom tunnelen, og resten ut på vanlig internett. Det er altså akkurat som for Macen selv.

**Ren gateway** virker uten VPN, og også med en split-tunnel-VPN tilkoblet (den andre enheten bruker da ikke VPN-en). Er en full-tunnel-VPN koblet til, stopper appen og ber deg koble fra VPN-en først.

Viktig om «Alt via VPN»:

- **Slå av IPv6 på enheten.** Gatewayen håndterer bare IPv4, og med IPv6 på kan trafikk gå rett via ruteren og utenom VPN-en. På Windows: Kontrollpanel → Nettverkstilkoblinger → adapteren → Egenskaper → fjern haken for «Internet Protocol Version 6 (TCP/IPv6)».

- **Kill switch ved full-tunnel-VPN.** Sender VPN-en all trafikk gjennom tunnelen, slår gatewayen på kill switch automatisk. Klientene kommer da bare ut gjennom VPN-en, og til nettet Macen selv står på (f.eks. en skriver hjemme). Faller VPN-en ut, blokkeres trafikken deres i stedet for å lekke ut på vanlig internett. Koble til VPN-en igjen, og stopp og start gatewayen.
- **Split-tunnel-VPN har ingen kill switch**, siden trafikk VPN-en ikke ruter skal gå ut på vanlig internett. Faller VPN-en ut, går all trafikk ut der. Appen varsler.
- **Lavere hastighet.** All trafikk går via Macen. Kablet nettverk på Macen hjelper.
- **Nettilgangen avhenger av Macen.** Går Macen i dvale eller stoppes gatewayen, mister enheten nettet til du setter gatewayen tilbake.

## DHCP-server på kabelporten

Med «Alt via VPN» eller «Ren gateway» kan du slå på **DHCP-server på kabelporten**. Det er nyttig når du skal sette opp utstyr som kobles rett i Macen med kabel, f.eks. UniFi-aksesspunkter.

```
UniFi-AP ──kabel──▶ Mac (en5, 192.168.50.1, DHCP) ──NAT──▶ Wi-Fi / VPN ──▶ UniFi-kontroller
```

- Kabelporten (innebygd Ethernet, USB- eller Thunderbolt-adapter) får sitt eget nett, standard `192.168.50.1/24`.
- Enhetene får adresse `.100–.200` (eller `.10–.99` hvis Macen selv har en adresse i det området), med Macen som gateway.
- **DNS:** tomt felt gir VPN-ens DNS (Alt via VPN) eller ruterens adresse (Ren gateway). Du kan skrive egne, skilt med komma.
- **Option 43:**
  - **UniFi-kontroller:** skriv kontrollerens IP, så lager appen riktig verdi: `01 04` + IP-adressen i hex. Eksempel: 192.168.15.10 blir `0104c0a80f0a`.
  - **Egen hex:** for annet utstyr. Kolon og mellomrom er lov.
- Før start viser appen om det sitter kabel i porten, og hvilken vei UniFi-kontrolleren nås (f.eks. «nås via utun4»).
- Mens gatewayen kjører, viser appen kabelstatus og enhetene som har fått adresse i denne økten.
- Kabelnettet kan ikke kollidere med nett Macen allerede når, verken lokalnettet (også om det er større enn /24) eller nett VPN-en ruter.
- Ved stopp fjernes adressen fra kabelporten, og porten settes tilbake slik den var.

Viktig:

- **Koble aldri kabelporten til et nett som allerede har en DHCP-server**, f.eks. hjemmeruteren. Da kan enheter der få feil adresse. DHCP-serveren kjører bare på kabelporten du velger, aldri på Wi-Fi.
- Kabelporten kan ikke være den samme som Macen bruker for å nå internett. Kabelnettet kan heller ikke være det samme nettet som Wi-Fi-en.
- Internettdeling i macOS bruker den samme DHCP-serveren og må være slått av.

Dette testes automatisk på en ekte Mac i GitHub Actions ved hver endring. Testen lager et virtuelt kabelpar, starter gatewayen med DHCP, og en testklient som oppfører seg som et UniFi-AP sjekker at den får adresse, gateway, DNS og riktig option 43.

## Feilsøking

- **Den andre enheten når ikke Macen.** Enkelte VPN-klienter (f.eks. Cisco Secure Client, GlobalProtect, Zscaler) har «local LAN access» av eller egne brannmurregler. Test med `ping <Mac-IP>` fra den andre enheten mens VPN-en er oppe.
- **Interne DNS-navn virker ikke.** Den andre enheten bruker ikke VPN-ens DNS. Bruk IP-adressen, legg navnet i `hosts`-filen, eller bruk VPN-ens DNS («Alt via VPN», eller DHCP, som deler den ut automatisk).
- **VPN-en koblet til på nytt.** Tunnelen kan få et nytt navn (`utun3` blir `utun5`). Stopp og start gatewayen på nytt.
- **Start feiler.** Feiler noe underveis, setter scriptet tilbake alt det rakk å endre (forwarding, pf-regler, kabelportens adresse, DHCP-serveren), så Macen aldri blir stående halvveis konfigurert. Feilmeldingen står i appens logg.
- **Macen eller appen krasjet mens gatewayen kjørte.** Etter omstart av Macen er alt borte av seg selv. Uten omstart kan du bare starte på nytt: en gjenglemt DHCP-server fra forrige gang stoppes automatisk.
- **Enheter på kabelporten får ikke adresse.** Se loggen med `sudo cat /var/log/vpn-gateway-bootpd.log`. Sjekk at Internettdeling er av, og at det ikke er en annen DHCP-server på kabelen (da slår DHCP-serveren seg av for å ikke lage kluss).
- **Appen åpner ikke** («kan ikke åpnes» / «skadet»). macOS-sperren er ikke fjernet. Kjør `xattr -dr com.apple.quarantine "/Applications/Mac as Gateway.app"` (se [Installere appen](#installere-appen)).
- **Sjekk regelverket.** Mange bedrifts-VPN-er har regler mot å dele tilgangen med andre enheter. Avklar med IT før du bruker dette mot en jobb-VPN.

## Endringer

- **9. desember 2026:** Kill switch ved full-tunnel-VPN. Menylinje-ikon, og appen fortsetter i menylinjen når vinduet lukkes mens gatewayen kjører. Kabelstatus og UniFi-rute i appen. «Hold Macen våken» kan endres mens gatewayen kjører. Strengere kontroll av kabelnettet mot nett Macen allerede når. Avviser tom DNS-liste, og avviser `--unifi` sammen med `--opt43`. DHCP-porten velger nå bare ekte kabelporter, og lagret port velges på nytt hvis den har blitt Macens internettport. Leases fra tidligere økter vises ikke. Releasen byttes ut uten nedetid. Ny CI-sjekk med shellcheck og Swift-modelltester.
- **0.1.13:** Gjennomgang og opprydding. Feiler start underveis, rulles alt tilbake. En gjenglemt DHCP-server etter krasj stoppes automatisk. VPN-ens DNS hentes fra tunnelen. Ressurs-IP valideres også i Terminal. Scriptet bruker bare systemverktøy. Appen foreslår aldri Macens internettport som DHCP-port. Flere tester på ekte Mac.
- **0.1.12:** Forbedret byggescript (`ditto`, signering uten `--deep`, nye forsøk for `hdiutil`).
- **0.1.11:** DHCP-server på kabelporten med option 43 (UniFi-kontroller eller egen hex), og visning av tilkoblede enheter.
- **0.1.4:** Tre moduser: Én ressurs via VPN, Alt via VPN (også split-tunnel) og Ren gateway.
- **0.1.3:** Første versjon av appen.

## Bygge selv

På en Mac med Xcode eller Command Line Tools (`xcode-select --install`):

```bash
./build.sh            # gir build/Mac as Gateway.app og build/MacAsGateway.dmg
```

GitHub Actions bygger automatisk ved hver push til `main` og oppdaterer releasen «latest» med den nye DMG-en. Endringer bare i README utløser ikke et nytt bygg. En tag som `v0.2.0` lager i tillegg en egen versjons-release.

Vedlikeholdsjobben **Vedlikehold** (Actions → Vedlikehold → Run workflow) sletter grener du oppgir (aldri `main`) og gamle byggfiler. Den nyeste byggfilen beholdes.

```
App/Sources/            SwiftUI-appen
App/Info.plist          App-metadata
App/AppIcon.png         Ikon (1024×1024)
scripts/vpn-gateway.sh  Scriptet som gjør jobben
scripts/ci-test.sh      Ende-til-ende-test (kjøres på en Mac i GitHub Actions)
scripts/dhcp-probe.py   DHCP-testklient som ber om option 43 som et UniFi-AP
Tests/main.swift        Tester for validering, hex-koding, rutekommandoer og leases
build.sh                Bygger .app og .dmg
```
