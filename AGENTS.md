# mac-as-gateway

Mac som gateway har Swift-kode i `App/` og nettverkslogikk i `scripts/vpn-gateway.sh`. Hold start, stopp og opprydding samordnet.

## Arbeidsflyt

- Les `README.md` og sjekk `git status` først. Bevar andres lokale endringer.
- Hold hemmeligheter og reelle kundedata utenfor Git. Bruk lokale testdata som standard.
- Oppdater README når bruksmåten endres. Oppgi hvilke kontroller du kjørte og hva som gjenstår.

## Kontroll

Kjør `bash -n scripts/vpn-gateway.sh` og se `Tests/main.swift`. Bruk en isolert Mac til `scripts/ci-test.sh` fordi testen endrer nettverksoppsettet.
