# Rekla: ticket attraverso le API

Rekla puo' creare, modificare ed eliminare i propri ticket in `segnalazioni_23` senza collegarsi
al database: chiama le API con un utente tecnico di Lizmap.

## Attivazione

1. **Lizmap → Amministrazione → Gruppi**: creare il gruppo `rekla` e metterci l'utente tecnico di
   Rekla. L'utente deve stare anche in un gruppo con il diritto "Accesso alle API da programmi".
   Nel gruppo `rekla` non vanno messe persone.
2. Una volta, dal superuser di PostgreSQL, **prima** di `applica`:
   ```bash
   psql -h 127.0.0.1 -U <superuser-postgres> -d segnalazioni_23 -f sql/esterni/rekla_segnalazioni_23.sql
   ```
   Se in `segn.segn_id` ci sono ticket doppi (stesso numero Rekla e stesso UUID) si ferma, li
   elenca e non cambia nulla: vanno tolti prima, perche' crea l'indice univoco che li impedisce.
   Allarga anche 4 colonne dell'archivio `audit.deleted_segn_rekla`, senza le quali un ticket con note
   oltre 255 caratteri non si puo' eliminare.
3. `prosit-api applica`, poi `tests/collaudo_rekla.sh https://<server>/lizmap <utente-tecnico> [certificato.crt]`.

## Come e' fatto

```
Rekla ─► modulo Lizmap ─► PostgREST ─► api.rekla_*()                    database "api"
                                          │ postgres_fdw, prosit_api_rw
                                          ▼
                        INSERT INTO rekla_api.comando ... RETURNING esito   segnalazioni_23
                                          │ trigger SECURITY DEFINER
                                          ▼
                        segn.segn_id · rekla_doc · ticket_relations · reporting_ticket
```

`prosit_api_rw` non ha permessi sulle tabelle: puo' solo inserire un comando tra quelli previsti.
I trigger di `segn.segn_id` (coordinate, coda verso Rekla, mail, registro) funzionano come prima.
Nel registro `audit.audit_log` queste operazioni compaiono con l'utente `prosit_api_rw`.

## Scrittura

Tutte `POST /rpc/...`, corpo JSON. Ogni chiamata e' una transazione: riesce tutta o non cambia nulla.

| Funzione | Corpo | Risposta |
|---|---|---|
| `rekla-ticket-crea` | `{"ticket": {...}, "documenti": ["https://..."]}` | `{"seg_id": 123, "creato": true}` |
| `rekla-ticket-aggiorna` | `{"seg_id": 123, "ticket": {"uuid": "#...", ...}, "documenti": [...]}` | `{"seg_id": 123, "aggiornato": true}` |
| `rekla-ticket-elimina` | `{"seg_id": 123, "uuid": "#..."}` | `{"seg_id": 123, "eliminato": true}` |
| `rekla-relazioni-imposta` | `{"padre": 123, "figli": [124, 125], "operatore": "..."}` | `{"padre": 123, "aggiunte": 2, "tolte": 0}` |
| `rekla-aggiornamenti-conferma` | `{"ids": [7, 8]}` | `{"confermati": 2}` |
| `rekla-aggiornamento-errore` | `{"id": 9, "descrizione": "..."}` | `{"id": 9, "errore": true}` |

- **crea** e' ripetibile: se il ticket (`rekla_id` + `uuid`) c'e' gia' restituisce la stessa riga con
  `creato: false`, senza modificarla. Se la risposta si perde, basta ripetere la richiesta.
- **aggiorna** cambia solo i campi inviati; un campo inviato vuoto viene svuotato. `documenti`
  sostituisce tutti gli allegati; se manca, restano quelli che ci sono.
- **aggiorna** ed **elimina** controllano che la riga sia di quell'`uuid`. Eliminare un ticket che non
  c'e' piu' risponde `eliminato: false`, senza errore.
- **relazioni-imposta**: i figli diventano esattamente quelli indicati (`[]` = nessuno).

Campi di `ticket`: `rekla_id`, `uuid`, `titolo`, `dettagli` (obbligatori in creazione), `nome`, `cognome`,
`email`, `telefono`, `tipo_disservizio`, `tipologia_contatto`, `modalita_risposta`, `via`, `civico`,
`id_oggetto`, `campi_aggiuntivi` (oggetto JSON), `note_urp`, `nome_ufficio`, `stato_ufficio`, `referente_urp`.
In creazione, senza `stato_ufficio` lo stato e' "Accettata" e senza `referente_urp` l'operatore e' "URP".

| Risposta | Significato | Cosa deve fare Rekla |
|---|---|---|
| 422 | dati non validi; `detail` elenca **tutti** i problemi, es. `note_urp troppo lungo (300 caratteri, massimo 255)` | mostrarlo sul ticket, **non** ripetere |
| 404 | il ticket non c'e' in ProSIT | non ripetere |
| 409 | un'altra richiesta sta lavorando sullo stesso ticket | ripetere |
| 502, 503, nessuna risposta | servizio non disponibile | ripetere piu' tardi |
| 401, 403 | utente, password, diritto o gruppo | avvisare l'amministratore |

Le lunghezze massime sono lette dalle colonne: se una colonna viene allargata, il controllo si adegua.

## Lettura

| Risorsa | Contenuto |
|---|---|
| `GET /rekla-aggiornamenti?order=action_date` | aggiornamenti di ProSIT da riportare in Rekla; dopo averli salvati, `rekla-aggiornamenti-conferma` |
| `GET /rekla-ticket-stati?update_date=gte.2026-12-01` | stato, operatore e nota dei ticket nati in Rekla (senza dati del cittadino) |
| `GET /rekla-stati?order=id` | stati previsti |
| `GET /rekla-vie?order=via` | vie e raggio di ricerca degli oggetti |
| `GET /rekla-civici?order=via,civico` | civici |
| `GET /segnalazioni-coordinate?order=id` | tema, tipo e posizione degli oggetti (risorsa gia' esistente) |

Al massimo 5000 righe per risposta: gli elenchi lunghi si leggono a pagine con `limit` e `offset`,
sempre con `order`. Gli oggetti vicini a un indirizzo li calcola Rekla sull'elenco che ha in memoria.

## Togliere tutto

Togliere da `config/api.yaml` il gruppo, le risorse `rekla-*` e `segn.rekla_api.comando`, cancellare
`sql/70_rekla.sql`, `prosit-api applica`; poi `DROP SCHEMA rekla_api CASCADE` su `segnalazioni_23`
(i ticket non vengono toccati) e, su `api`, le funzioni `api.rekla_*`.
