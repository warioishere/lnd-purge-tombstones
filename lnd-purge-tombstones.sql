-- Deletes the leftover state of closed channels from lnd's Postgres KV store.
--
-- Since v0.21, lnd on Postgres closes a channel by flipping its entry in the outpoint index
-- and leaves the channel bucket, including the revocation log, on disk. This
-- script removes those buckets in short transactions.
--
--   Report only, writes nothing to lnd's tables:
--     psql "$DSN" -X -f lnd-purge-tombstones.sql
--
--   Delete, with lnd stopped:
--     psql "$DSN" -X -v delete=yes -f lnd-purge-tombstones.sql
--
-- A channel is only deleted if the outpoint index says "closed" AND its close
-- summary says it is fully resolved. Anything else is kept. The outpoint index,
-- the close summary, the historical channel and the forwarding packages stay,
-- so closedchannels keeps working.
--
-- The script can be interrupted and started again at any time. The "closed"
-- marker is never touched, and lnd checks it before it reads a channel bucket.
-- The exception is the optional migration behind db.prune-revocation, which
-- reads every bucket: with that option set, let the script finish before
-- starting lnd.

\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
\if :{?delete}
\else
  \set delete no
\endif
\if :{?batch}
\else
  \set batch 250000
\endif

SELECT set_config('purge.delete', :'delete', false),
       set_config('purge.batch', :'batch', false) \g /dev/null

SET search_path = public, pg_temp;
SET statement_timeout = 0;
SET lock_timeout = '10s';
SET client_min_messages = notice;

-- Steer the planner towards index lookups by parent_id, so that it does not
-- read the whole table.
SET enable_seqscan = off;
SET enable_hashjoin = off;
SET enable_mergejoin = off;

-- Raises an error if anything else is connected to this database. Postgres hides
-- backend_type of other roles' sessions from unprivileged users, so a hidden
-- type counts as a client. Background workers have no usesysid.
CREATE FUNCTION pg_temp.assert_alone() RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    others text;
BEGIN
    SELECT string_agg(format('pid %s (user %s, app "%s", from %s)', pid,
                             usename, application_name,
                             coalesce(client_addr::text, 'local')), ', ')
      INTO others
      FROM pg_stat_activity
     WHERE datname = current_database()
       AND pid <> pg_backend_pid()
       AND usesysid IS NOT NULL
       AND coalesce(backend_type, 'client backend') = 'client backend';

    IF others IS NOT NULL THEN
        RAISE EXCEPTION 'other sessions are connected: %', others
            USING HINT = 'Stop lnd and every other client of this database, '
                         'then run the script again.';
    END IF;
END $$;

DO $$
BEGIN
    IF current_setting('purge.delete') NOT IN ('yes', 'no') THEN
        RAISE EXCEPTION 'delete must be "yes" or "no"';
    END IF;
    IF current_setting('purge.batch')::bigint < 1 THEN
        RAISE EXCEPTION 'batch must be at least 1';
    END IF;
    IF current_setting('purge.delete') = 'yes' THEN
        PERFORM pg_temp.assert_alone();
    END IF;
END $$;

-- One row per channel bucket: open-chan-bucket -> node -> chain -> channel.
CREATE TEMP TABLE chans AS
WITH top AS MATERIALIZED (
    SELECT
        (SELECT id FROM channeldb_kv WHERE parent_id IS NULL
            AND key = 'open-chan-bucket'::bytea) AS open_id,
        (SELECT id FROM channeldb_kv WHERE parent_id IS NULL
            AND key = 'outpoint-bucket'::bytea) AS outpoint_id,
        (SELECT id FROM channeldb_kv WHERE parent_id IS NULL
            AND key = 'closed-chan-bucket'::bytea) AS closed_id
)
SELECT
    chan.id AS chan_id,
    node.key AS node_pub,
    (SELECT string_agg(lpad(to_hex(get_byte(chan.key, i)), 2, '0'), ''
                       ORDER BY i DESC)
       FROM generate_series(0, 31) i)
    || ':' || ('x' || encode(substring(chan.key FROM 33 FOR 4), 'hex'))
                ::bit(32)::bigint AS channel_point,
    CASE
        -- The index value is a TLV record: type 0, length 1, status.
        WHEN idx.value = '\x000100'::bytea THEN 'open'
        WHEN idx.value IS DISTINCT FROM '\x000101'::bytea
            THEN 'keep: unknown index entry'
        WHEN summary.value IS NULL THEN 'keep: no close summary'
        WHEN length(summary.value) < 171
             OR substring(summary.value FROM 1 FOR 36) <> chan.key
            THEN 'keep: unreadable close summary'
        -- Byte 170 is the IsPending flag of the close summary.
        WHEN get_byte(summary.value, 170) = 0 THEN 'purge'
        WHEN get_byte(summary.value, 170) = 1 THEN 'keep: close still pending'
        ELSE 'keep: unreadable close summary'
    END AS state
FROM top
JOIN channeldb_kv node ON node.parent_id = top.open_id
    AND node.value IS NULL
JOIN channeldb_kv chain ON chain.parent_id = node.id
    AND chain.value IS NULL
JOIN channeldb_kv chan ON chan.parent_id = chain.id
    AND chan.value IS NULL AND length(chan.key) = 36
LEFT JOIN channeldb_kv idx ON idx.parent_id = top.outpoint_id
    AND idx.key = chan.key
LEFT JOIN channeldb_kv summary ON summary.parent_id = top.closed_id
    AND summary.key = chan.key;

\echo
\echo 'Channel buckets by state:'
SELECT state, count(*) AS channels FROM pg_temp.chans GROUP BY state ORDER BY state;

\echo 'Closed channels that can be purged:'
SELECT c.channel_point, encode(c.node_pub, 'hex') AS peer,
       (SELECT count(*) FROM channeldb_kv d WHERE d.parent_id = c.chan_id)
       + (SELECT coalesce(sum((SELECT count(*) FROM channeldb_kv e
                                WHERE e.parent_id = b.id)), 0)
            FROM channeldb_kv b
           WHERE b.parent_id = c.chan_id AND b.value IS NULL) AS rows
  FROM pg_temp.chans c
 WHERE state = 'purge'
 ORDER BY rows DESC;

-- This block commits after every batch, so it must not run inside an outer
-- transaction (no psql -1).
DO $$
DECLARE
    batch     bigint := current_setting('purge.batch')::bigint;
    chan_ids  bigint[];
    chan      bigint;
    sub_ids   bigint[];
    sub       bigint;
    prev_key  bytea;
    upto_key  bytea;
    n         bigint;
    chan_rows bigint;
    total     bigint := 0;
    pos       int := 0;
    point     text;
BEGIN
    IF current_setting('purge.delete') <> 'yes' THEN
        RAISE NOTICE 'Report only, nothing was deleted.';
        RETURN;
    END IF;

    SELECT coalesce(array_agg(chan_id ORDER BY chan_id), '{}')
      INTO chan_ids FROM pg_temp.chans WHERE state = 'purge';

    FOREACH chan IN ARRAY chan_ids LOOP
        pos := pos + 1;
        chan_rows := 0;
        SELECT channel_point INTO point FROM pg_temp.chans WHERE chan_id = chan;

        -- Empty the nested buckets first. The revocation log is one of them
        -- and holds nearly all rows.
        SELECT coalesce(array_agg(id), '{}') INTO sub_ids
          FROM channeldb_kv WHERE parent_id = chan AND value IS NULL;

        FOREACH sub IN ARRAY sub_ids LOOP
            -- Walk the keys in order, so that no batch has to step over the
            -- dead index entries of the batches before it.
            prev_key := ''::bytea;
            LOOP
                PERFORM pg_temp.assert_alone();

                SELECT key INTO upto_key FROM channeldb_kv
                 WHERE parent_id = sub AND key > prev_key
                 ORDER BY key OFFSET batch - 1 LIMIT 1;

                IF upto_key IS NULL THEN
                    DELETE FROM channeldb_kv
                     WHERE parent_id = sub AND key > prev_key;
                    GET DIAGNOSTICS n = ROW_COUNT;
                    -- Drop the bucket together with its last keys. lnd's
                    -- prune-revocation migration panics on an empty one.
                    DELETE FROM channeldb_kv WHERE id = sub;
                    n := n + 1;
                ELSE
                    DELETE FROM channeldb_kv
                     WHERE parent_id = sub AND key > prev_key
                       AND key <= upto_key;
                    GET DIAGNOSTICS n = ROW_COUNT;
                END IF;
                COMMIT;

                chan_rows := chan_rows + n;
                IF upto_key IS NOT NULL THEN
                    RAISE NOTICE '  % rows deleted from %', chan_rows, point;
                END IF;

                EXIT WHEN upto_key IS NULL;
                prev_key := upto_key;
            END LOOP;
        END LOOP;

        -- The foreign key cascade removes the few rows left in the bucket.
        PERFORM pg_temp.assert_alone();
        SELECT count(*) INTO n FROM channeldb_kv WHERE parent_id = chan;
        DELETE FROM channeldb_kv WHERE id = chan;
        COMMIT;

        chan_rows := chan_rows + n + 1;
        total := total + chan_rows;
        RAISE NOTICE '[%/%] % done, % rows', pos,
            array_length(chan_ids, 1), point, chan_rows;
    END LOOP;

    RAISE NOTICE 'Finished: % channels, % rows deleted.', pos, total;
    RAISE NOTICE 'Next: start lnd, then run VACUUM (ANALYZE) channeldb_kv;';
    RAISE NOTICE 'That makes the space reusable. The files only shrink with '
                 'VACUUM FULL, which needs lnd stopped, or pg_repack.';
END $$;
