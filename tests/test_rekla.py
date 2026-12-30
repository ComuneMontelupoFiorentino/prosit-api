#!/usr/bin/env python3
"""Collaudo delle funzioni per Rekla attraverso il vero PostgREST (ambiente di prova).

Prerequisiti: tests/installa_test.sh, poi PostgREST in ascolto con jwt-secret = segreto HMAC di prova.
  python3 tests/test_rekla.py <url-postgrest> <segreto>          (serve PyJWT)
Le verifiche leggono il database finto segnalazioni_23 come superuser.
"""
import concurrent.futures as cf, json, subprocess, sys, time, urllib.error, urllib.request
import jwt

URL, SEGRETO = sys.argv[1].rstrip("/"), sys.argv[2]
ok = ko = 0


def sql(q, db="segnalazioni_23", utente="postgres", pw="postgres"):
    p = subprocess.run(["psql", "-X", "-At", "-h", "127.0.0.1", "-p", "5433", "-U", utente, "-d", db, "-c", q],
                       capture_output=True, text=True, env={"PGPASSWORD": pw, "PATH": "/usr/bin:/bin"})
    return (p.stdout + p.stderr).strip()


def ruolo(login, gruppi):
    g = ",".join(f"'{x}'" for x in gruppi)
    return sql(f"SELECT api_auth.gateway_utente('{login}','{login}','',ARRAY[{g}]::text[],'programma')", "api", "api_gateway", "gw_test")


def chiama(metodo, percorso, corpo=None, chi="rekla"):
    r, gruppi = UTENTI[chi]
    tok = jwt.encode({"iss": "prosit-lizmap", "aud": "prosit-api", "sub": chi, "nome": chi, "email": "", "gruppi": gruppi,
                      "auth": "programma", "role": r, "exp": int(time.time()) + 60}, SEGRETO, "HS256")
    q = urllib.request.Request(URL + percorso, method=metodo, data=None if corpo is None else json.dumps(corpo).encode(),
                               headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(q) as h:
            t = h.read()
            return h.status, json.loads(t) if t else None
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def prova(nome, cond, visto=""):
    global ok, ko
    if cond:
        ok += 1; print("OK ", nome)
    else:
        ko += 1; print("KO ", nome, "->", visto)


UTENTI = {"rekla": (ruolo("rekla", ["rekla", "tecnici_api"]), ["rekla", "tecnici_api"]),
          "altro": (ruolo("altro", ["urp"]), ["urp"])}
rpc = lambda f, c, chi="rekla": chiama("POST", "/rpc/rekla_" + f, c, chi)
N = int(time.time())          # numeri Rekla nuovi a ogni lancio


def ticket(n, **k):
    return {"rekla_id": n, "uuid": f"#u{n}", "nome": "Prova", "cognome": "Collaudo", "email": "p@example.it", "telefono": "055",
            "titolo": "Buca", "dettagli": "Testo \"con\" 'apici' è — ok", "tipo_disservizio": "strade", "via": "VIA ROMA", "civico": "1",
            "note_urp": "", "nome_ufficio": "Ufficio", "stato_ufficio": "Accettata", "referente_urp": "Operatore",
            "campi_aggiuntivi": "{\"a\": [1, 2]}", **k}


DOC = ["https://rekla.example.it/a.pdf", "https://rekla.example.it/b.jpg"]

# --- creazione
s, r = rpc("ticket_crea", {"ticket": ticket(N), "documenti": DOC})
prova("crea ticket", s == 200 and r["creato"], (s, r)); A = r.get("seg_id")
prova("valori scritti", sql(f"SELECT seg_i_rek_alias, additional_fields->'a'->>1, seg_o_n IS NULL, isfrom, rtrim(stato_segn), seg_o_desc FROM segn.segn_id WHERE seg_id={A}")
      == f"#u{N}|2|t|rekla|Accettata|Testo \"con\" 'apici' è — ok")
prova("allegati scritti", sql(f"SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N}'") == "2")
s, r = rpc("ticket_crea", {"ticket": ticket(N), "documenti": DOC})
prova("stessa richiesta ripetuta: stessa riga", s == 200 and r == {"seg_id": A, "creato": False}, (s, r))
with cf.ThreadPoolExecutor(20) as ex:
    ris = list(ex.map(lambda _: rpc("ticket_crea", {"ticket": ticket(N + 1), "documenti": DOC}), range(20)))
righe = sql(f"SELECT count(*) FROM segn.segn_id WHERE seg_i_rek_n='{N+1}'")
prova("20 richieste insieme: una sola riga", righe == "1" and sum(1 for x in ris if x[0] == 200 and x[1]["creato"]) == 1, (righe, ris))
prova("20 richieste insieme: solo 200 o 409", {x[0] for x in ris} <= {200, 409}, {x[0] for x in ris})
print("    esiti:", {c: sum(1 for x in ris if x[0] == c) for c in {x[0] for x in ris}})
prova("20 richieste insieme: allegati non doppi", sql(f"SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N+1}'") == "2")
s, r = rpc("ticket_crea", {"ticket": ticket(N + 1)}); B = r["seg_id"]
prova("dopo il 409 si ritrova la riga", s == 200 and not r["creato"], (s, r))
with cf.ThreadPoolExecutor(20) as ex:
    ris = list(ex.map(lambda i: rpc("ticket_crea", {"ticket": ticket(N + 10 + i)}), range(20)))
prova("20 ticket diversi insieme: tutti creati", all(x[0] == 200 and x[1]["creato"] for x in ris), {x[0] for x in ris})

# --- controlli sui dati
s, r = rpc("ticket_crea", {"ticket": ticket(N + 2, note_urp="x" * 300)})
prova("testo troppo lungo: rifiutato con il nome del campo", s == 400 and "note_urp troppo lungo (300 caratteri, massimo 255)" in r["message"], (s, r))
s, r = rpc("ticket_crea", {"ticket": ticket(N + 2, titolo="", stato_ufficio="Inventato", pippo=1)})
prova("tutti gli errori insieme", s == 400 and all(x in r["message"] for x in ("titolo obbligatorio", "Inventato", "pippo")), (s, r))
s, r = rpc("ticket_crea", {"ticket": ticket(N + 2), "documenti": ["javascript:alert(1)"]})
prova("allegato non valido: non resta nemmeno il ticket", s == 400 and sql(f"SELECT count(*) FROM segn.segn_id WHERE seg_i_rek_n='{N+2}'") == "0", (s, r))
s, r = rpc("ticket_crea", {"ticket": ticket(N + 2, titolo="'); DROP TABLE x;--")})
prova("caratteri SQL trattati come testo", s == 200, (s, r)); C = r.get("seg_id")

# --- modifica
s, r = rpc("ticket_aggiorna", {"seg_id": A, "ticket": {"uuid": f"u{N}", "note_urp": "vista"}})
prova("modifica dei soli campi inviati", s == 200 and sql(f"SELECT seg_o_n, seg_o_ogg, seg_i_nc FROM segn.segn_id WHERE seg_id={A}") == "vista|Buca|Prova", (s, r))
prova("documenti non inviati: restano", sql(f"SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N}'") == "2")
s, r = rpc("ticket_aggiorna", {"seg_id": A, "ticket": ticket(N), "documenti": DOC[:1]})
prova("allegati sostituiti", s == 200 and sql(f"SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N}'") == "1", (s, r))
s, r = rpc("ticket_aggiorna", {"seg_id": A, "ticket": ticket(N + 1)})
prova("modifica della riga di un altro ticket: rifiutata", s == 400 and "altro ticket" in r["message"], (s, r))
s, r = rpc("ticket_aggiorna", {"seg_id": 99999999, "ticket": ticket(N)})
prova("modifica di riga inesistente (il modulo la traduce in 404)", r["code"] == "P0002", (s, r))
with cf.ThreadPoolExecutor(8) as ex:
    ris = [x[0] for x in ex.map(lambda i: rpc("ticket_aggiorna", {"seg_id": A, "ticket": ticket(N, note_urp=str(i)), "documenti": DOC}), range(8))]
prova("8 modifiche insieme: solo 200 o 409, allegati non doppi", 200 in ris and set(ris) <= {200, 409}
      and sql(f"SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N}'") == "2", ris)

# --- relazioni
s, r = rpc("relazioni_imposta", {"padre": A, "figli": [B, C], "operatore": "Op"})
prova("due figli", s == 200 and r["aggiunte"] == 2, (s, r))
s, r = rpc("relazioni_imposta", {"padre": A, "figli": [B]})
prova("un figlio tolto", s == 200 and (r["aggiunte"], r["tolte"]) == (0, 1), (s, r))
s, r = rpc("relazioni_imposta", {"padre": C, "figli": [B]})
prova("figlio gia' di un altro: spiegato", s == 400 and "altro padre" in r["message"], (s, r))
s, r = rpc("relazioni_imposta", {"padre": A, "figli": [A]})
prova("figlio di se stesso: rifiutato", s == 400, (s, r))

# --- letture e coda
s, r = chiama("GET", f"/rekla_ticket_stati?rekla_id=eq.{N}")
prova("stato del ticket, senza dati personali", s == 200 and r[0]["stato"] == "Accettata" and not {"nome", "seg_i_nc", "email"} & set(r[0]), (s, r))
s, r = chiama("GET", "/rekla_stati?order=id"); prova("elenco stati", s == 200 and r and r[0]["stato"] == "Accettata", (s, r))
s, r = chiama("GET", "/rekla_vie?via=eq.VIA%20ROMA"); prova("vie con raggio", s == 200 and r == [{"via": "VIA ROMA", "raggio": 150}], (s, r))
s, r = chiama("GET", "/rekla_civici?via=eq.VIA%20ROMA&order=civico"); prova("civici della via", s == 200 and [x["civico"] for x in r] == ["1", "2/A"], (s, r))
s, r = chiama("GET", "/rekla_aggiornamenti?order=action_date"); prova("coda: solo quelli per Rekla", s == 200 and len(r) >= 2, (s, r))
ids = [x["id"] for x in r]
s, r = rpc("aggiornamento_errore", {"id": ids[1], "descrizione": "nessun ticket"}); prova("segna errore", s == 200, (s, r))
s, r = rpc("aggiornamenti_conferma", {"ids": ids[:1]}); prova("conferma", s == 200 and r["confermati"] == 1, (s, r))
s, r = chiama("GET", "/rekla_aggiornamenti"); prova("confermati ed errati fuori dalla coda", not {x["id"] for x in r} & set(ids[:2]), (s, r))
altri = sql("SELECT id FROM segn.reporting_ticket WHERE is_from='prosit' LIMIT 1")
if altri:
    s, r = rpc("aggiornamenti_conferma", {"ids": [int(altri)]}); prova("non tocca la coda di altri sistemi", r["confermati"] == 0, (s, r))

# --- eliminazione
s, r = rpc("ticket_elimina", {"seg_id": A, "uuid": "#sbagliato"}); prova("elimina con uuid sbagliato: rifiutata", s == 400 and "altro ticket" in r["message"], (s, r))
s, r = rpc("ticket_elimina", {"seg_id": A, "uuid": f"#u{N}"})
prova("elimina con relazioni e allegati", s == 200 and r["eliminato"] and sql(f"SELECT (SELECT count(*) FROM segn.segn_id WHERE seg_id={A}) + (SELECT count(*) FROM segn.rekla_doc WHERE seg_i_rek_n='{N}') + (SELECT count(*) FROM segn.ticket_relations WHERE parent_ticket_id={A})") == "0", (s, r))
s, r = rpc("ticket_elimina", {"seg_id": A, "uuid": f"#u{N}"}); prova("elimina ripetuta: nessun errore", s == 200 and not r["eliminato"], (s, r))

# --- permessi
s, r = rpc("ticket_crea", {"ticket": ticket(N + 3)}, "altro"); prova("altro utente non crea", s == 403, (s, r))
s, r = rpc("ticket_elimina", {"seg_id": B, "uuid": f"#u{N+1}"}, "altro"); prova("altro utente non elimina", s == 403, (s, r))
s, r = chiama("GET", "/rekla_ticket_stati", None, "altro"); prova("altro utente non legge le viste di Rekla", s == 403, (s, r))
s, r = chiama("GET", "/segnalazioni?limit=1", None, "altro")
prova("segnalazioni senza email e telefono", s == 200 and not {"seg_i_pvt_mail", "seg_i_pvt_tel"} & set(r[0]), (s, r))
rw = lambda q: sql(q, utente="prosit_api_rw", pw="rw_test")
prova("prosit_api_rw non esegue le funzioni interne", "permission denied" in rw("SELECT rekla_api.ticket_elimina('{}')"))
prova("prosit_api_rw non legge la coda", "permission denied" in rw("SELECT * FROM rekla_api.aggiornamenti"))
prova("operazione non prevista", "non prevista" in rw("INSERT INTO rekla_api.comando (operazione, richiesta) VALUES ('altro','{}')"))

for i in [N + 1, N + 2] + [N + 10 + i for i in range(20)]:
    sql(f"DELETE FROM segn.segn_id WHERE seg_i_rek_n='{i}'; DELETE FROM segn.rekla_doc WHERE seg_i_rek_n='{i}'")
print(f"\nSuperati: {ok}   Falliti: {ko}")
sys.exit(ko > 0)
