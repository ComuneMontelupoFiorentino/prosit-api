-- ============================================================================
-- PROSIT API v2 — REKLA: OGGETTI NEL DATABASE segnalazioni_23
-- ============================================================================
-- Da superuser, sul database segnalazioni_23 (NON su "api"), PRIMA di "prosit-api applica":
--   psql -h 127.0.0.1 -U <superuser-postgres> -d segnalazioni_23 -f sql/esterni/rekla_segnalazioni_23.sql
-- Rilanciabile. Tutto in una transazione: se qualcosa non va, non resta nulla a meta'.
--
-- Crea lo schema "rekla_api":
--   viste di sola lettura (prosit_api_ro):  stati, vie, civici, ticket_stati, aggiornamenti
--   vista "comando" (prosit_api_rw):        unico punto di scrittura. Un INSERT esegue una
--     delle operazioni previste e restituisce l'esito (INSERT ... RETURNING esito).
--
-- prosit_api_rw NON riceve permessi sulle tabelle: puo' solo inserire un comando. Le
-- operazioni girano con i diritti di chi ha creato lo schema (SECURITY DEFINER), cosi'
-- funzionano anche i trigger di segn.segn_id, che scrivono in altre tabelle.
-- Ogni comando e' una transazione: o riesce tutto (ticket e allegati) o niente.
--
-- Errori:  22023 dati non validi, P0002 ticket inesistente, 23505 un'altra richiesta
--          sta lavorando sullo stesso ticket (409: ripetere).
-- ============================================================================
\set ON_ERROR_STOP on
SET client_min_messages = warning;
BEGIN;

-- ----------------------------------------------------------------------------
-- Un ticket di Rekla non puo' essere inserito due volte. L'indice e' la vera garanzia:
-- due richieste contemporanee non si vedono tra loro (ognuna lavora sulla propria fotografia).
-- ----------------------------------------------------------------------------
DO $$
DECLARE v text;
BEGIN
  IF to_regclass('segn.segn_id_rekla_uq') IS NOT NULL THEN RETURN; END IF;
  SELECT string_agg(righe, '; ') INTO v FROM (
    SELECT 'Rekla ' || seg_i_rek_n || ' -> righe ' || string_agg(seg_id::text, ', ' ORDER BY seg_id) AS righe
      FROM segn.segn_id
     WHERE isfrom = 'rekla' AND seg_i_rek_alias IS NOT NULL AND seg_i_rek_n IS NOT NULL
     GROUP BY seg_i_rek_n, seg_i_rek_alias HAVING count(*) > 1) d;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION 'In segn.segn_id ci sono ticket doppi, da togliere prima: %', v;
  END IF;
  CREATE UNIQUE INDEX segn_id_rekla_uq ON segn.segn_id (seg_i_rek_n, seg_i_rek_alias)
   WHERE isfrom = 'rekla' AND seg_i_rek_alias IS NOT NULL AND seg_i_rek_n IS NOT NULL;
END $$;

-- L'archivio dei ticket eliminati aveva 4 colonne piu' strette di segn.segn_id: un ticket con note
-- oltre 255 caratteri non si poteva eliminare ("value too long"). Stessa larghezza della tabella.
ALTER TABLE IF EXISTS audit.deleted_segn_rekla
  ALTER COLUMN seg_s_chv_n   TYPE text,
  ALTER COLUMN segn_s_ass_n  TYPE text,
  ALTER COLUMN segn_s_prob_n TYPE text,
  ALTER COLUMN seg_i_ty_cont TYPE varchar(255);

CREATE SCHEMA IF NOT EXISTS rekla_api;
REVOKE ALL ON SCHEMA rekla_api FROM PUBLIC;
COMMENT ON SCHEMA rekla_api IS 'Prosit API v2: operazioni di Rekla sui ticket (vedi prosit-api/sql/esterni)';

-- ============================================================================
-- LETTURA
-- ============================================================================
CREATE OR REPLACE VIEW rekla_api.stati AS
  SELECT id, rtrim(stato)::text AS stato FROM segn.stato_segn_list;

CREATE OR REPLACE VIEW rekla_api.civici AS
  SELECT DISTINCT acc_a_top_rif::text AS via, acc_a_civico_comp::text AS civico
    FROM segn.accessi_foreign WHERE acc_a_top_rif IS NOT NULL;

-- raggio: meta' della lunghezza della via, per cercare gli oggetti vicini senza civico
CREATE OR REPLACE VIEW rekla_api.vie AS
  SELECT v.via, d.raggio
    FROM (SELECT DISTINCT acc_a_top_rif::text AS via FROM segn.accessi_foreign WHERE acc_a_top_rif IS NOT NULL) v
    LEFT JOIN (SELECT s_a_del_den::text AS via, round(public.st_length(geom_diss) / 2)::integer AS raggio
                 FROM segn.stradario_foreign_diss) d USING (via);

-- stato dei ticket nati in Rekla: nessun dato del cittadino
CREATE OR REPLACE VIEW rekla_api.ticket_stati AS
  SELECT seg_id, seg_i_rek_n::text AS rekla_id, seg_i_rek_alias::text AS uuid, rtrim(stato_segn)::text AS stato,
         date_gen::text AS data, rtrim(op_gen)::text AS operatore, note_gen AS note, update_date
    FROM segn.segn_id WHERE seg_i_rek_n IS NOT NULL;

-- coda degli aggiornamenti di ProSIT da riportare in Rekla
CREATE OR REPLACE VIEW rekla_api.aggiornamenti AS
  SELECT id, action_description, action_user, action_date, id_ticket, id_prosit, action_ty, status
    FROM segn.reporting_ticket WHERE is_from = 'rekla' AND error_fields = false;

-- vie e civici arrivano da tabelle esterne: la vista deve appartenere a chi ha gia'
-- il collegamento (lo stesso proprietario di segn.ident_coord, che legge le stesse tabelle)
DO $$
DECLARE o name := (SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'segn.ident_coord'::regclass);
BEGIN
  EXECUTE format('GRANT USAGE, CREATE ON SCHEMA rekla_api TO %I', o);
  EXECUTE format('ALTER VIEW rekla_api.civici OWNER TO %I', o);
  EXECUTE format('ALTER VIEW rekla_api.vie OWNER TO %I', o);
END $$;

-- ============================================================================
-- SCRITTURA: funzioni interne (non eseguibili da nessuno, le chiama il trigger)
-- ============================================================================

-- #abc123 e abc123 sono lo stesso UUID; nel database si scrive sempre con il cancelletto
CREATE OR REPLACE FUNCTION rekla_api.uuid_norm(p text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog AS $$
  SELECT '#' || NULLIF(ltrim(btrim(p), '#'), '')
$$;

-- Dal ticket di Rekla (nomi dei campi di Rekla) alle colonne di segn.segn_id, con i controlli.
-- Restituisce solo le colonne corrispondenti ai campi inviati; stringa vuota = nessun valore.
CREATE OR REPLACE FUNCTION rekla_api.colonne_ticket(p jsonb, p_nuovo boolean) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE
  mappa constant jsonb := '{
    "rekla_id": "seg_i_rek_n", "uuid": "seg_i_rek_alias",
    "nome": "seg_i_nc", "cognome": "seg_i_cog", "email": "seg_i_pvt_mail", "telefono": "seg_i_pvt_tel",
    "titolo": "seg_o_ogg", "dettagli": "seg_o_desc", "tipo_disservizio": "seg_t_mat",
    "tipologia_contatto": "seg_i_ty_cont", "modalita_risposta": "seg_i_pvt_rx",
    "via": "seg_l_ind", "civico": "seg_l_civ", "id_oggetto": "segn_ogg_gen",
    "campi_aggiuntivi": "additional_fields", "note_urp": "seg_o_n", "nome_ufficio": "office_manager",
    "stato_ufficio": "stato_segn", "referente_urp": "seg_s_ac_op"}';
  r      jsonb := '{}';
  errori text[] := '{}';
  k      text;
  col    text;
  val    text;
  lim    integer;
BEGIN
  IF jsonb_typeof(p) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'ticket: serve un oggetto JSON.';
  END IF;
  FOR k IN SELECT jsonb_object_keys(p) LOOP
    col := mappa ->> k;
    IF col IS NULL THEN
      errori := errori || format('campo sconosciuto "%s"', left(k, 40));
      CONTINUE;
    END IF;
    IF k = 'campi_aggiuntivi' THEN
      -- oggetto JSON, oppure lo stesso oggetto scritto come stringa
      IF jsonb_typeof(p -> k) IN ('object', 'array') THEN
        r := r || jsonb_build_object(col, p -> k);
      ELSIF COALESCE(p ->> k, '') = '' THEN
        r := r || jsonb_build_object(col, NULL);
      ELSE
        BEGIN
          r := r || jsonb_build_object(col, (p ->> k)::jsonb);
        EXCEPTION WHEN invalid_text_representation THEN
          errori := errori || 'campi_aggiuntivi non e'' un JSON valido'::text;
        END;
      END IF;
      CONTINUE;
    END IF;
    IF jsonb_typeof(p -> k) IN ('object', 'array') THEN
      errori := errori || format('%s deve essere un testo', k);
      CONTINUE;
    END IF;
    val := NULLIF(p ->> k, '');
    IF k = 'uuid' THEN val := rekla_api.uuid_norm(val); END IF;
    IF k = 'rekla_id' AND (val !~ '^[1-9][0-9]{0,9}$' OR val::bigint > 2147483647) THEN
      errori := errori || 'rekla_id deve essere un numero'::text;
    END IF;
    -- lunghezza massima letta dalla tabella: se la colonna viene allargata vale subito
    SELECT CASE WHEN a.atttypid = 'varchar'::regtype AND a.atttypmod > 4 THEN a.atttypmod - 4 END INTO lim
      FROM pg_attribute a WHERE a.attrelid = 'segn.segn_id'::regclass AND a.attname = col;
    IF length(val) > lim THEN
      errori := errori || format('%s troppo lungo (%s caratteri, massimo %s)', k, length(val), lim);
    END IF;
    IF k = 'stato_ufficio' AND val IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM segn.stato_segn_list s WHERE rtrim(s.stato) = val) THEN
      errori := errori || format('stato_ufficio "%s" non previsto', left(val, 40));
    END IF;
    r := r || jsonb_build_object(col, val);
  END LOOP;
  -- obbligatori: tutti in creazione; in modifica non si possono svuotare
  FOREACH k IN ARRAY ARRAY['rekla_id', 'uuid', 'titolo', 'dettagli'] LOOP
    IF (p_nuovo OR r ? (mappa ->> k)) AND r ->> (mappa ->> k) IS NULL THEN
      errori := errori || format('%s obbligatorio', k);
    END IF;
  END LOOP;
  IF cardinality(errori) > 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Ticket non valido: ' || array_to_string(errori, '; ') || '.';
  END IF;
  RETURN r;
END $$;

-- Sostituisce gli allegati del ticket. p_doc assente o null: restano quelli che ci sono.
CREATE OR REPLACE FUNCTION rekla_api.allegati(p_rekla_id text, p_doc jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF p_doc IS NULL OR jsonb_typeof(p_doc) = 'null' THEN RETURN; END IF;
  IF jsonb_typeof(p_doc) <> 'array' OR EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_doc) e
        WHERE jsonb_typeof(e) <> 'string' OR e #>> '{}' !~* '^https?://[^[:space:]]+$') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'documenti: serve un elenco di indirizzi http(s).';
  END IF;
  DELETE FROM segn.rekla_doc WHERE seg_i_rek_n = p_rekla_id;
  INSERT INTO segn.rekla_doc (seg_i_rek_n, doc_id, path_doc)
  SELECT p_rekla_id, (SELECT COALESCE(max(doc_id), 0) FROM segn.rekla_doc) + n, d
    FROM jsonb_array_elements_text(p_doc) WITH ORDINALITY x(d, n);
END $$;

CREATE OR REPLACE FUNCTION rekla_api.ticket_crea(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  c  jsonb := rekla_api.colonne_ticket(p -> 'ticket', true);
  t  segn.segn_id;
  id integer;
BEGIN
  -- richiesta ripetuta (risposta persa per strada): si restituisce la riga gia' inserita
  SELECT s.seg_id INTO id FROM segn.segn_id s
   WHERE s.seg_i_rek_n = c ->> 'seg_i_rek_n' AND s.seg_i_rek_alias = c ->> 'seg_i_rek_alias'
   ORDER BY s.seg_id DESC LIMIT 1;
  IF id IS NOT NULL THEN
    RETURN jsonb_build_object('seg_id', id, 'creato', false);
  END IF;
  t := jsonb_populate_record(NULL::segn.segn_id, c);
  BEGIN
    INSERT INTO segn.segn_id (seg_i_rek_n, seg_i_rek_alias, seg_i_nc, seg_i_cog, seg_i_pvt_mail, seg_i_pvt_tel,
      seg_o_ogg, seg_o_desc, seg_t_mat, seg_i_ty_cont, seg_i_pvt_rx, seg_l_ind, seg_l_civ, segn_ogg_gen,
      additional_fields, seg_o_n, office_manager, stato_segn, seg_s_ac_op)
    VALUES (t.seg_i_rek_n, t.seg_i_rek_alias, t.seg_i_nc, t.seg_i_cog, t.seg_i_pvt_mail, t.seg_i_pvt_tel,
      t.seg_o_ogg, t.seg_o_desc, t.seg_t_mat, t.seg_i_ty_cont, t.seg_i_pvt_rx, t.seg_l_ind, t.seg_l_civ, t.segn_ogg_gen,
      t.additional_fields, t.seg_o_n, t.office_manager, COALESCE(t.stato_segn, 'Accettata'), COALESCE(t.seg_s_ac_op, 'URP'))
    RETURNING seg_id INTO id;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Ticket gia'' in corso di inserimento: ripetere la richiesta.';
  END;
  PERFORM rekla_api.allegati(t.seg_i_rek_n, p -> 'documenti');
  RETURN jsonb_build_object('seg_id', id, 'creato', true);
END $$;

-- Riga del ticket, bloccata, dopo aver controllato che sia davvero di quell'UUID
CREATE OR REPLACE FUNCTION rekla_api.riga(p_seg_id text, p_uuid text) RETURNS segn.segn_id
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE t segn.segn_id;
BEGIN
  IF p_seg_id IS NULL OR p_seg_id !~ '^[0-9]{1,9}$' OR rekla_api.uuid_norm(p_uuid) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'seg_id e uuid obbligatori.';
  END IF;
  SELECT * INTO t FROM segn.segn_id s WHERE s.seg_id = p_seg_id::integer FOR UPDATE;
  IF t.seg_id IS NOT NULL AND rekla_api.uuid_norm(t.seg_i_rek_alias) IS DISTINCT FROM rekla_api.uuid_norm(p_uuid) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('La riga %s appartiene a un altro ticket.', p_seg_id);
  END IF;
  RETURN t;
END $$;

-- Cambia solo i campi inviati
CREATE OR REPLACE FUNCTION rekla_api.ticket_aggiorna(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  c jsonb := rekla_api.colonne_ticket(p -> 'ticket', false);
  t segn.segn_id := rekla_api.riga(p ->> 'seg_id', p #>> '{ticket,uuid}');
BEGIN
  IF t.seg_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Ticket non trovato.';
  END IF;
  IF c ? 'seg_i_rek_n' AND t.seg_i_rek_n IS NOT NULL AND t.seg_i_rek_n <> c ->> 'seg_i_rek_n' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = format('La riga %s appartiene a un altro ticket.', t.seg_id);
  END IF;
  t := jsonb_populate_record(t, c);
  UPDATE segn.segn_id s SET
    seg_i_rek_n = t.seg_i_rek_n, seg_i_rek_alias = t.seg_i_rek_alias, seg_i_nc = t.seg_i_nc, seg_i_cog = t.seg_i_cog,
    seg_i_pvt_mail = t.seg_i_pvt_mail, seg_i_pvt_tel = t.seg_i_pvt_tel, seg_o_ogg = t.seg_o_ogg, seg_o_desc = t.seg_o_desc,
    seg_t_mat = t.seg_t_mat, seg_i_ty_cont = t.seg_i_ty_cont, seg_i_pvt_rx = t.seg_i_pvt_rx, seg_l_ind = t.seg_l_ind,
    seg_l_civ = t.seg_l_civ, segn_ogg_gen = t.segn_ogg_gen, additional_fields = t.additional_fields, seg_o_n = t.seg_o_n,
    office_manager = t.office_manager, stato_segn = t.stato_segn, seg_s_ac_op = t.seg_s_ac_op
   WHERE s.seg_id = t.seg_id;
  PERFORM rekla_api.allegati(t.seg_i_rek_n, p -> 'documenti');
  RETURN jsonb_build_object('seg_id', t.seg_id, 'aggiornato', true);
END $$;

-- Ripetibile: se la riga non c'e' piu' risponde eliminato=false senza errore
CREATE OR REPLACE FUNCTION rekla_api.ticket_elimina(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  t segn.segn_id := rekla_api.riga(p ->> 'seg_id', p ->> 'uuid');
BEGIN
  IF t.seg_id IS NULL THEN
    RETURN jsonb_build_object('seg_id', (p ->> 'seg_id')::integer, 'eliminato', false);
  END IF;
  DELETE FROM segn.ticket_relations WHERE parent_ticket_id = t.seg_id OR child_ticket_id = t.seg_id;
  DELETE FROM segn.rekla_doc d WHERE d.seg_i_rek_n = t.seg_i_rek_n
     AND NOT EXISTS (SELECT 1 FROM segn.segn_id s WHERE s.seg_i_rek_n = t.seg_i_rek_n AND s.seg_id <> t.seg_id);
  DELETE FROM segn.segn_id s WHERE s.seg_id = t.seg_id;
  RETURN jsonb_build_object('seg_id', t.seg_id, 'eliminato', true);
END $$;

-- I figli del ticket diventano esattamente quelli indicati ([] = nessuno)
CREATE OR REPLACE FUNCTION rekla_api.relazioni_imposta(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  v_padre integer := (p ->> 'padre')::integer;
  v_figli integer[];
  v       text;
  n_tolte integer;
  n_messe integer;
BEGIN
  IF v_padre IS NULL OR jsonb_typeof(p -> 'figli') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'padre e figli obbligatori.';
  END IF;
  v_figli := ARRAY(SELECT DISTINCT x::integer FROM jsonb_array_elements_text(p -> 'figli') x WHERE x IS NOT NULL);
  -- (attenzione ai nomi: segn.segn_id ha colonne che si chiamano x e y)
  SELECT string_agg(e.num::text, ', ') INTO v FROM unnest(v_padre || v_figli) e(num)
   WHERE NOT EXISTS (SELECT 1 FROM segn.segn_id s WHERE s.seg_id = e.num AND s.seg_i_rek_n IS NOT NULL);
  IF v IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Ticket di Rekla non trovati: ' || v || '.';
  END IF;
  IF v_padre = ANY (v_figli) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Un ticket non puo'' essere figlio di se stesso.';
  END IF;
  SELECT string_agg(child_ticket_id || ' (padre ' || parent_ticket_id || ')', ', ') INTO v
    FROM segn.ticket_relations WHERE child_ticket_id = ANY (v_figli) AND parent_ticket_id <> v_padre;
  IF v IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Ticket gia'' collegati a un altro padre: ' || v || '.';
  END IF;
  DELETE FROM segn.ticket_relations WHERE parent_ticket_id = v_padre AND child_ticket_id <> ALL (v_figli);
  GET DIAGNOSTICS n_tolte = ROW_COUNT;
  INSERT INTO segn.ticket_relations (parent_ticket_id, child_ticket_id, created_by)
  SELECT v_padre, x, COALESCE(NULLIF(btrim(p ->> 'operatore'), ''), 'Rekla') FROM unnest(v_figli) x
   WHERE NOT EXISTS (SELECT 1 FROM segn.ticket_relations r WHERE r.parent_ticket_id = v_padre AND r.child_ticket_id = x);
  GET DIAGNOSTICS n_messe = ROW_COUNT;
  RETURN jsonb_build_object('padre', v_padre, 'aggiunte', n_messe, 'tolte', n_tolte);
END $$;

-- Aggiornamenti ricevuti: escono dalla coda (il trigger della tabella li archivia)
CREATE OR REPLACE FUNCTION rekla_api.aggiornamenti_conferma(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE n integer;
BEGIN
  DELETE FROM segn.reporting_ticket r
   WHERE r.is_from = 'rekla' AND r.id IN (SELECT x::integer FROM jsonb_array_elements_text(p -> 'ids') x);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN jsonb_build_object('confermati', n);
END $$;

CREATE OR REPLACE FUNCTION rekla_api.aggiornamento_errore(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  UPDATE segn.reporting_ticket r SET error_fields = true, error_desc = left(p ->> 'descrizione', 2000)
   WHERE r.is_from = 'rekla' AND r.id = (p ->> 'id')::integer;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Aggiornamento non trovato.';
  END IF;
  RETURN jsonb_build_object('id', (p ->> 'id')::integer, 'errore', true);
END $$;

-- ----------------------------------------------------------------------------
-- Vista dei comandi: vuota in lettura, l'INSERT esegue
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW rekla_api.comando AS
  SELECT NULL::text AS operazione, NULL::jsonb AS richiesta, NULL::jsonb AS esito WHERE false;

CREATE OR REPLACE FUNCTION rekla_api.esegui() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  NEW.esito := CASE NEW.operazione
    WHEN 'ticket_crea'            THEN rekla_api.ticket_crea(NEW.richiesta)
    WHEN 'ticket_aggiorna'        THEN rekla_api.ticket_aggiorna(NEW.richiesta)
    WHEN 'ticket_elimina'         THEN rekla_api.ticket_elimina(NEW.richiesta)
    WHEN 'relazioni_imposta'      THEN rekla_api.relazioni_imposta(NEW.richiesta)
    WHEN 'aggiornamenti_conferma' THEN rekla_api.aggiornamenti_conferma(NEW.richiesta)
    WHEN 'aggiornamento_errore'   THEN rekla_api.aggiornamento_errore(NEW.richiesta)
  END;
  IF NEW.esito IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Operazione non prevista.';
  END IF;
  NEW.richiesta := NULL;
  RETURN NEW;
EXCEPTION WHEN serialization_failure OR deadlock_detected THEN
  -- due richieste insieme sulla stessa riga: 409 come per l'inserimento, si ripete
  RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Ticket in uso da un''altra richiesta: ripetere la richiesta.';
END $$;

DROP TRIGGER IF EXISTS esegui ON rekla_api.comando;
CREATE TRIGGER esegui INSTEAD OF INSERT ON rekla_api.comando FOR EACH ROW EXECUTE FUNCTION rekla_api.esegui();

-- ============================================================================
-- PERMESSI: solo ai due utenti dei collegamenti della Prosit API
-- ============================================================================
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA rekla_api FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA rekla_api FROM PUBLIC, prosit_api_ro, prosit_api_rw;
GRANT USAGE ON SCHEMA rekla_api TO prosit_api_ro, prosit_api_rw;
GRANT SELECT ON rekla_api.stati, rekla_api.vie, rekla_api.civici, rekla_api.ticket_stati, rekla_api.aggiornamenti
   TO prosit_api_ro;
GRANT SELECT, INSERT ON rekla_api.comando TO prosit_api_rw;   -- SELECT serve solo a RETURNING

-- prova di lettura: se un collegamento non funziona, si annulla tutto
\echo 'Schema rekla_api: righe leggibili'
SELECT (SELECT count(*) FROM rekla_api.stati) AS stati, (SELECT count(*) FROM rekla_api.vie) AS vie,
       (SELECT count(*) FROM rekla_api.civici) AS civici, (SELECT count(*) FROM rekla_api.ticket_stati) AS ticket,
       (SELECT count(*) FROM rekla_api.aggiornamenti) AS aggiornamenti;

COMMIT;
