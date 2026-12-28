# mac-as-gateway

Mac som gateway har Swift-kode i `App/` og nettverkslogikk i `scripts/vpn-gateway.sh`. Hold start, stopp og opprydding samordnet.

## Arbeidsflyt

- Sjekk `git status` først og les relevante deler av `README.md`. Bevar andres lokale endringer.
- Hold hemmeligheter og reelle kundedata utenfor Git. Bruk lokale testdata som standard.
- Oppdater README når bruksmåten endres. Oppgi hvilke kontroller du kjørte og hva som gjenstår.

## Kontekst og sikkerhet

- Les kun filer og dokumentasjon relevante for oppgaven; unngå full repoanalyse med mindre det er nødvendig.
- Gjør små, målrettede endringer. Kjør relevante tester og utvid testdekningen ved behov.
- Unngå unødvendig kommandoutskrift og hold svar korte.
- Ikke rull ut eller endre produksjonssystemer eller nettverksutstyr uten eksplisitt godkjenning.
- Bevar opprydding av NAT, DHCP og routing ved stopp eller feil, og unngå utilsiktede endringer i vertens nettverk.

## Kontroll

Kjør `bash -n scripts/vpn-gateway.sh` og se `Tests/main.swift`. Bruk en isolert Mac til `scripts/ci-test.sh` fordi testen endrer nettverksoppsettet.
