-- ============================================================================
-- PROSIT API v2 — FUNZIONI PER REKLA (da superuser, \connect api)
-- ============================================================================
--   POST /rpc/rekla-ticket-crea              nuovo ticket con allegati (ripetibile senza doppioni)
--   POST /rpc/rekla-ticket-aggiorna          modifica dei soli campi inviati
--   POST /rpc/rekla-ticket-elimina           cancellazione, solo se l'UUID corrisponde
--   POST /rpc/rekla-relazioni-imposta        figli di un ticket padre
--   POST /rpc/rekla-aggiornamenti-conferma   toglie dalla coda gli aggiornamenti ricevuti
--   POST /rpc/rekla-aggiornamento-errore     segna un aggiornamento come non applicabile
-- Le letture sono risorse di config/api.yaml: rekla-stati, rekla-vie, rekla-civici,
-- rekla-ticket-stati, rekla-aggiornamenti (e segnalazioni-coordinate per gli oggetti).
--
-- La logica sta in segnalazioni_23, schema rekla_api (sql/esterni/rekla_segnalazioni_23.sql,
-- da eseguire prima): qui si inoltra soltanto. Le puo' chiamare solo il gruppo "rekla".
-- ============================================================================
\set ON_ERROR_STOP on

CREATE OR REPLACE FUNCTION api_auth.rekla_comando(p_operazione text, p_richiesta jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE v jsonb;
BEGIN
  EXECUTE format('INSERT INTO %s (operazione, richiesta) VALUES ($1, $2) RETURNING esito',
                 api_auth.tabella_esterna('segn.rekla_api.comando')) INTO v USING p_operazione, p_richiesta;
  RETURN v;
END $$;

CREATE OR REPLACE FUNCTION api.rekla_ticket_crea(ticket jsonb, documenti jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('ticket_crea', jsonb_build_object('ticket', ticket, 'documenti', documenti))
$$;
CREATE OR REPLACE FUNCTION api.rekla_ticket_aggiorna(seg_id integer, ticket jsonb, documenti jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('ticket_aggiorna', jsonb_build_object('seg_id', seg_id, 'ticket', ticket, 'documenti', documenti))
$$;
CREATE OR REPLACE FUNCTION api.rekla_ticket_elimina(seg_id integer, uuid text) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('ticket_elimina', jsonb_build_object('seg_id', seg_id, 'uuid', uuid))
$$;
CREATE OR REPLACE FUNCTION api.rekla_relazioni_imposta(padre integer, figli integer[], operatore text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('relazioni_imposta', jsonb_build_object('padre', padre, 'figli', figli, 'operatore', operatore))
$$;
CREATE OR REPLACE FUNCTION api.rekla_aggiornamenti_conferma(ids integer[]) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('aggiornamenti_conferma', jsonb_build_object('ids', COALESCE(ids, '{}')))
$$;
CREATE OR REPLACE FUNCTION api.rekla_aggiornamento_errore(id integer, descrizione text) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT api_auth.rekla_comando('aggiornamento_errore', jsonb_build_object('id', id, 'descrizione', descrizione))
$$;

COMMENT ON FUNCTION api.rekla_ticket_crea(jsonb, jsonb) IS 'Rekla: nuovo ticket con allegati; se esiste gia'' (rekla_id + uuid) restituisce quello';
COMMENT ON FUNCTION api.rekla_ticket_aggiorna(integer, jsonb, jsonb) IS 'Rekla: modifica i campi inviati del ticket (l''uuid deve corrispondere)';
COMMENT ON FUNCTION api.rekla_ticket_elimina(integer, text) IS 'Rekla: elimina il ticket con relazioni e allegati (l''uuid deve corrispondere)';
COMMENT ON FUNCTION api.rekla_relazioni_imposta(integer, integer[], text) IS 'Rekla: imposta i ticket figli di un padre';
COMMENT ON FUNCTION api.rekla_aggiornamenti_conferma(integer[]) IS 'Rekla: conferma gli aggiornamenti ricevuti (escono dalla coda)';
COMMENT ON FUNCTION api.rekla_aggiornamento_errore(integer, text) IS 'Rekla: segna un aggiornamento che non si puo'' applicare';

DO $$
DECLARE f regprocedure;
BEGIN
  REVOKE ALL ON FUNCTION api_auth.rekla_comando(text, jsonb) FROM PUBLIC;
  ALTER FUNCTION api_auth.rekla_comando(text, jsonb) OWNER TO api_scrittore;
  FOR f IN SELECT oid::regprocedure FROM pg_proc WHERE pronamespace = 'api'::regnamespace AND proname LIKE 'rekla\_%' LOOP
    EXECUTE format('ALTER FUNCTION %s OWNER TO api_scrittore', f);
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO grp_rekla', f);
  END LOOP;
END $$;
