#!/usr/bin/env bash
# =============================================================================
# Collaudo delle funzioni per Rekla, attraverso Lizmap vero (vedi docs/REKLA.md).
#   tests/collaudo_rekla.sh https://<server>/lizmap <utente-tecnico> [certificato.crt]
# Solo su un server di PROVA: crea un ticket finto e lo elimina alla fine.
# La password viene chiesta e non compare tra i processi. Con un certificato autofirmato:
# indicare il file .crt; se manca, il certificato non viene verificato (solo per questa prova).
# =============================================================================
set -uo pipefail
B=${1:?indirizzo di Lizmap, es. https://gis.example.it/lizmap}/api.php/prosit/v2; UT=${2:?utente tecnico}; CRT=${3:-}
[ -n "${PROSIT_PW:-}" ] || { read -r -s -p "Password di $UT: " PROSIT_PW; echo; }
TLS=(-k); [ -n "$CRT" ] && TLS=(--cacert "$CRT")
OK=0; KO=0; CORPO=""
q=${PROSIT_PW//\\/\\\\}; q=${q//\"/\\\"}
t(){ # t <descrizione> <stato> <regex> <percorso> [corpo-json]
  local out c a=()
  [ $# -ge 5 ] && a=(-X POST -H 'Content-Type: application/json' -d "$5")
  out=$(curl -s "${TLS[@]}" --max-time 60 -K - -w '\n%{http_code}' "${a[@]}" "$B/$4" <<<"user = \"$UT:$q\"")
  c=${out##*$'\n'}; CORPO=${out%$'\n'*}
  if [ "$c" = "$2" ] && grep -qE -- "$3" <<<"$CORPO"; then echo "OK  $1"; OK=$((OK+1)); else echo "KO  $1 (stato $c, atteso $2): ${CORPO:0:250}"; KO=$((KO+1)); fi
}
N=$(( 2000000000 + $(date +%s) % 100000000 )); U="#collaudo$N"
T(){ printf '{"ticket":{"rekla_id":%s,"uuid":"%s","titolo":"Collaudo API","dettagli":"Ticket di prova, si elimina da solo","note_urp":"%s"},"documenti":["https://example.it/prova.pdf"]}' "$N" "$U" "${1:-}"; }

t "accesso e gruppo rekla" 200 '"rekla"' rpc/io
t "stati" 200 'Accettata' 'rekla-stati?order=id'
t "vie" 200 '"via"' 'rekla-vie?limit=3&order=via'
t "civici" 200 '"civico"' 'rekla-civici?limit=3&order=via,civico'
t "oggetti" 200 '"ident"' 'segnalazioni-coordinate?limit=3&order=id'
t "stato dei ticket" 200 '"seg_id"' 'rekla-ticket-stati?limit=1&order=seg_id.desc&select=seg_id,stato'
t "coda degli aggiornamenti" 200 '^\[' 'rekla-aggiornamenti?limit=1&select=id'
t "recapiti dei cittadini non leggibili" 400 '' 'segnalazioni?limit=1&select=seg_i_pvt_mail'
t "campo troppo lungo: 422 con spiegazione" 422 'note_urp troppo lungo' rpc/rekla-ticket-crea "$(T "$(printf 'x%.0s' {1..300})")"
t "crea" 200 '"creato": *true' rpc/rekla-ticket-crea "$(T)"
ID=$(grep -oP '"seg_id": *\K[0-9]+' <<<"$CORPO")
if [ -n "$ID" ]; then
  t "crea di nuovo: stessa riga" 200 "\"seg_id\": *$ID\b.*false|false.*\"seg_id\": *$ID\b" rpc/rekla-ticket-crea "$(T)"
  t "modifica" 200 'aggiornato' rpc/rekla-ticket-aggiorna "{\"seg_id\":$ID,\"ticket\":{\"uuid\":\"$U\",\"note_urp\":\"modificato\"}}"
  t "elimina con uuid sbagliato: rifiutato" 422 'altro ticket' rpc/rekla-ticket-elimina "{\"seg_id\":$ID,\"uuid\":\"#sbagliato\"}"
  t "elimina" 200 '"eliminato": *true' rpc/rekla-ticket-elimina "{\"seg_id\":$ID,\"uuid\":\"$U\"}"
  t "elimina di nuovo: nessun errore" 200 '"eliminato": *false' rpc/rekla-ticket-elimina "{\"seg_id\":$ID,\"uuid\":\"$U\"}"
fi
echo; echo "Superati: $OK   Falliti: $KO"; [ $KO -eq 0 ]
