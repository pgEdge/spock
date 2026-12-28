-- spock--main--exception-replay.sql (development increment)
--
-- spock.replay_exception(table_name, dry_run)
--
-- Re-apply row changes stored in spock.exception_log for one table, in commit
-- order.  This recovers rows lost before the decompress-on-apply fix existed
-- (receiver-side compression silently dropped INSERTs and dead-lettered
-- UPDATE/DELETEs).
--
-- Recovery shape per operation:
--   INSERT  -> upsert on the target's primary key (idempotent; a row that
--             already arrived is updated in place, not duplicated)
--   UPDATE  -> upsert on the primary key.  The "did not find row to be
--             updated" exceptions store only the new row (remote_old_tup is
--             empty), so the PK comes from the new row itself.
--   DELETE  -> delete using the replica-identity columns stored in
--             remote_old_tup.
--
-- If the target is a compressed TimescaleDB chunk it is decompressed first.
-- Writes are stamped with the exception's remote_origin via
-- spock.replay_set_origin() so they are not echoed back to the node they came
-- from.  Applied rows are removed from spock.exception_log.  DDL exceptions
-- are never replayed.

CREATE OR REPLACE FUNCTION spock.replay_exception(
    table_name text,
    dry_run boolean DEFAULT false
)
RETURNS TABLE (
    remote_commit_ts timestamptz,
    command_counter  integer,
    operation        text,
    status           text,
    detail           text
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_relid      oid;
    v_fullrel    text;
    v_rec        record;
    v_cols       text[];
    v_vals       text[];
    v_setlist    text;
    v_collist    text;
    v_vallist    text;
    v_conflict   text;
    v_upsert     text;
    v_del        text;
    v_prev_origin oid;
    v_compressed boolean;
BEGIN
    -- Resolve the relation.  The exception handler stores the bare relation
    -- name (for hypertable chunks the chunk name under _timescaledb_internal).
    IF position('.' in table_name) > 0 THEN
        SELECT c.oid INTO STRICT v_relid
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = split_part(table_name, '.', 1)
          AND c.relname = split_part(table_name, '.', 2);
    ELSE
        SELECT c.oid INTO STRICT v_relid
        FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE c.relname = table_name
          AND n.nspname NOT IN ('pg_catalog','information_schema')
        ORDER BY (n.nspname = 'public') DESC, n.nspname
        LIMIT 1;
    END IF;

    v_fullrel := format('%I.%I',
        (SELECT n.nspname FROM pg_namespace n
          JOIN pg_class c ON c.relnamespace = n.oid WHERE c.oid = v_relid),
        (SELECT c.relname FROM pg_class c WHERE c.oid = v_relid));

    FOR v_rec IN
        SELECT e.ctid, e.remote_origin, e.remote_commit_ts, e.command_counter,
               e.operation, e.remote_old_tup, e.remote_new_tup
        FROM spock.exception_log e
        WHERE e.table_name = (SELECT relname FROM pg_class WHERE oid = v_relid)
        ORDER BY e.remote_commit_ts, e.command_counter
    LOOP
        replay_exception.remote_commit_ts := v_rec.remote_commit_ts;
        replay_exception.command_counter  := v_rec.command_counter;
        replay_exception.operation        := v_rec.operation;

        IF dry_run THEN
            replay_exception.status := 'skipped';
            replay_exception.detail := 'dry run';
            RETURN NEXT;
            CONTINUE;
        END IF;

        IF v_rec.operation = 'DDL' THEN
            replay_exception.status := 'skipped';
            replay_exception.detail := 'DDL exceptions are not replayed';
            RETURN NEXT;
            CONTINUE;
        END IF;

        -- Decompress the target chunk if it is compressed (no-op otherwise).
        BEGIN
            PERFORM public.decompress_chunk(v_relid, true);
        EXCEPTION WHEN OTHERS THEN
            NULL;  -- not a chunk / already uncompressed
        END;

        -- Attribute the write to the node the change came from.
        v_prev_origin := spock.replay_set_origin(v_rec.remote_origin);

        BEGIN
            IF v_rec.operation IN ('INSERT','UPDATE') THEN
                IF v_rec.remote_new_tup IS NULL THEN
                    RAISE EXCEPTION 'no remote_new_tup stored';
                END IF;

                SELECT array_agg(e->>'attname' ORDER BY a.attnum),
                       array_agg(CASE WHEN (e->'value') = 'null'::jsonb
                                      THEN NULL
                                      ELSE (e->'value') #>> '{}' END ORDER BY a.attnum)
                  INTO v_cols, v_vals
                FROM jsonb_array_elements(v_rec.remote_new_tup) e
                JOIN pg_attribute a
                  ON a.attrelid = v_relid
                 AND a.attname = e->>'attname'
                 AND a.attnum > 0 AND NOT a.attisdropped;

                IF v_cols IS NULL OR cardinality(v_cols) = 0 THEN
                    RAISE EXCEPTION 'stored row has no columns matching the local table';
                END IF;

                v_collist := (SELECT string_agg(quote_ident(c), ', ') FROM unnest(v_cols) c);
                v_vallist := (SELECT string_agg(
                                  CASE WHEN v IS NULL THEN 'NULL'
                                       ELSE quote_literal(v) END, ', ')
                              FROM unnest(v_vals) v);

                -- Upsert on the primary key.
                SELECT string_agg(quote_ident(a.attname), ', ')
                  INTO v_conflict
                FROM pg_index i
                JOIN pg_attribute a
                  ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
                WHERE i.indrelid = v_relid AND i.indisprimary;

                IF v_conflict IS NULL THEN
                    RAISE EXCEPTION 'target has no primary key; cannot replay idempotently';
                END IF;

                v_setlist := (SELECT string_agg(
                                  quote_ident(c) || ' = ' ||
                                  CASE WHEN v IS NULL THEN 'NULL' ELSE quote_literal(v) END,
                                  ', ')
                              FROM unnest(v_cols) WITH ORDINALITY
                                   AS t(c, ord)
                              JOIN unnest(v_vals) WITH ORDINALITY AS u(v, ord)
                                ON u.ord = t.ord);

                v_upsert := format('INSERT INTO %s (%s) VALUES (%s) ON CONFLICT (%s) DO UPDATE SET %s',
                                   v_fullrel, v_collist, v_vallist, v_conflict, v_setlist);
                EXECUTE v_upsert;

            ELSIF v_rec.operation = 'DELETE' THEN
                IF v_rec.remote_old_tup IS NULL THEN
                    RAISE EXCEPTION 'no remote_old_tup (replica identity) stored';
                END IF;

                SELECT string_agg(
                           quote_ident(e->>'attname') || ' = ' ||
                           CASE WHEN (e->'value') = 'null'::jsonb
                                THEN 'NULL'
                                ELSE quote_literal((e->'value') #>> '{}') END,
                           ' AND ')
                  INTO v_del
                FROM jsonb_array_elements(v_rec.remote_old_tup) e
                JOIN pg_attribute a
                  ON a.attrelid = v_relid
                 AND a.attname = e->>'attname'
                 AND a.attnum > 0 AND NOT a.attisdropped;

                IF v_del IS NULL THEN
                    RAISE EXCEPTION 'stored identity has no columns matching the local table';
                END IF;

                EXECUTE format('DELETE FROM %s WHERE %s', v_fullrel, v_del);
            ELSE
                RAISE EXCEPTION 'unsupported operation %', v_rec.operation;
            END IF;

            DELETE FROM spock.exception_log WHERE ctid = v_rec.ctid;

            PERFORM spock.replay_set_origin(v_prev_origin);
            replay_exception.status := 'applied';
            replay_exception.detail := NULL;
            RETURN NEXT;
        EXCEPTION WHEN OTHERS THEN
            PERFORM spock.replay_set_origin(v_prev_origin);
            replay_exception.status := 'failed';
            replay_exception.detail := SQLERRM;
            RETURN NEXT;
        END;
    END LOOP;
END;
$$;
