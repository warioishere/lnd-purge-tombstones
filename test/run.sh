#!/usr/bin/env bash
# Runs the purge script against databases written by real lnd code.
# Needs docker, git and go. Usage: test/run.sh [postgres image]
set -euo pipefail

image=${1:-postgres:18}
here=$(cd "$(dirname "$0")" && pwd)
sql=$here/../lnd-purge-tombstones.sql
work=$(mktemp -d)
pg=lnd-purge-tombstones-test-$$
trap 'docker rm -f "$pg" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

old=v0.21.8-beta
new=v0.22.0-beta

for tag in $old $new; do
    git clone -q --depth 1 --branch "$tag" \
        https://github.com/lightningnetwork/lnd.git "$work/$tag" 2>/dev/null
    cp "$here/purge_test.go" "$work/$tag/channeldb/zz_purge_test.go"
    cp "$here/compat_${tag%.*}.go.txt" \
        "$work/$tag/channeldb/zz_purge_compat_test.go"
    # lnd's TestMain starts an embedded Postgres that these tests don't use.
    rm "$work/$tag/channeldb/setup_test.go"
    (cd "$work/$tag" &&
        go test -tags kvdb_postgres -c -o "$work/test-$tag" ./channeldb)
done

docker run -d --name "$pg" -e POSTGRES_PASSWORD=test \
    -p 127.0.0.1::5432 "$image" >/dev/null
port=$(docker port "$pg" 5432 | head -1 | sed 's/.*://')
until docker exec "$pg" psql -h 127.0.0.1 -U postgres -c 'SELECT 1' \
    >/dev/null 2>&1; do sleep 1; done

newdb() { docker exec "$pg" createdb -U postgres "$1"; }
query() { docker exec "$pg" psql -XqAt -U postgres -d "$1" -c "$2"; }
purge() {
    docker exec -i "$pg" psql -X -U postgres -d "$1" "${@:2}" <"$sql" 2>&1
}
lnd() { # tag, database, test, [FINAL=1]
    echo "-- lnd $1: $3 ($2)"
    (cd "$work/$1/channeldb" &&
        PG_DSN="postgres://postgres:test@127.0.0.1:$port/$2?sslmode=disable" \
            SNAP="$work/$2.json" FINAL="${4:-}" \
            "$work/test-$1" -test.run "^$3\$" >"$work/log" 2>&1) ||
        { cat "$work/log"; exit 1; }
}
fail() { echo "FAIL: $*"; exit 1; }

echo "== purge before the upgrade"
newdb before
lnd $old before TestPurgeSetup
rows=$(query before 'SELECT count(*) FROM channeldb_kv')
purge before >/dev/null
[ "$rows" = "$(query before 'SELECT count(*) FROM channeldb_kv')" ] ||
    fail "the report changed the table"
# Include unrelated records under every channel. Compare the entire table
# against the original minus exactly six logs and their five entries each.
query before "
    WITH extra AS (
        INSERT INTO channeldb_kv (parent_id, key)
        SELECT parent_id, 'future-bucket'::bytea FROM channeldb_kv
         WHERE key = 'revocation-log'::bytea RETURNING id
    )
    INSERT INTO channeldb_kv (parent_id, key, value)
        SELECT id, int8send(1), 'keep'::bytea FROM extra;
    CREATE TABLE expected AS
        WITH logs AS (
            SELECT l.id FROM channeldb_kv l
              JOIN channeldb_kv c ON c.id = l.parent_id
              JOIN channeldb_kv s ON s.key = c.key
              JOIN channeldb_kv root ON root.id = s.parent_id
             WHERE l.key = 'revocation-log'::bytea
               AND root.key = 'closed-chan-bucket'::bytea
               AND substring(s.value FROM 171 FOR 1) = '\x00'::bytea
        )
        SELECT * FROM channeldb_kv k WHERE NOT EXISTS (
            SELECT 1 FROM logs WHERE logs.id IN (k.id, k.parent_id)
        )"
[ "$(query before 'SELECT (SELECT count(*) FROM channeldb_kv) - count(*) FROM expected')" = 36 ] ||
    fail "unexpected fixture"
purge before -v delete=yes -v batch=2 | grep Finished
purge before -v delete=yes | grep 'Finished: 0'
[ "$(query before 'SELECT count(*) FROM expected e FULL JOIN channeldb_kv k USING (id)
    WHERE e.* IS DISTINCT FROM k.*')" = 0 ] || fail "unexpected changes outside logs"
[ "$(query before 'SELECT count(*) FROM channeldb_kv')" -lt "$rows" ] ||
    fail "nothing was deleted"
lnd $old before TestPurgeVerify
lnd $new before TestPurgeVerify 1

echo "== purge after the upgrade"
newdb after
lnd $old after TestPurgeSetup
lnd $new after TestPurgeVerify
purge after -v delete=yes | grep Finished
lnd $new after TestPurgeVerify 1

echo "== refuse while another session is connected"
newdb busy
lnd $new busy TestPurgeSetup
rows=$(query busy 'SELECT count(*) FROM channeldb_kv')
docker exec -d "$pg" psql -U postgres -d busy -c 'SELECT pg_sleep(5)'
sleep 1
if out=$(purge busy -v delete=yes); then fail "did not refuse"; fi
grep -q 'other sessions are connected' <<<"$out" || fail "wrong error: $out"
sleep 5
[ "$rows" = "$(query busy 'SELECT count(*) FROM channeldb_kv')" ] ||
    fail "deleted rows although it refused"

echo "== refuse while a session of a role with hidden details is connected"
newdb role
lnd $new role TestPurgeSetup
query role "CREATE ROLE kvowner LOGIN;
    GRANT CREATE ON SCHEMA public TO kvowner;
    ALTER TABLE channeldb_kv OWNER TO kvowner"
rows=$(query role 'SELECT count(*) FROM channeldb_kv')
docker exec -d "$pg" psql -U postgres -d role -c 'SELECT pg_sleep(5)'
sleep 1
if out=$(purge role -U kvowner -v delete=yes); then fail "did not refuse"; fi
grep -q 'other sessions are connected' <<<"$out" || fail "wrong error: $out"
sleep 5
[ "$rows" = "$(query role 'SELECT count(*) FROM channeldb_kv')" ] ||
    fail "deleted rows although it refused"

echo "== lnd with prune-revocation starts after an interrupted purge"
newdb stopped
lnd $old stopped TestPurgeSetup
# Give the first purgeable channel a legacy revocation log, and make the
# delete of the current log fail after the legacy log has been removed.
query stopped "
    WITH victim AS (
        SELECT c.id FROM channeldb_kv c
          JOIN channeldb_kv i ON i.key = c.key AND i.value = '\\x000101'
         WHERE c.value IS NULL AND length(c.key) = 36
           AND EXISTS (SELECT 1 FROM channeldb_kv l WHERE l.parent_id = c.id
                          AND l.key = 'revocation-log'::bytea)
         ORDER BY c.id LIMIT 1
    ), log AS (
        INSERT INTO channeldb_kv (key, parent_id)
        SELECT 'revocation-log-key'::bytea, id FROM victim RETURNING id
    )
    INSERT INTO channeldb_kv (key, value, parent_id)
    SELECT int8send(g), '\\x00', log.id FROM log, generate_series(0, 4) g;
    CREATE FUNCTION stop() RETURNS trigger LANGUAGE plpgsql AS
        'BEGIN RAISE EXCEPTION ''stopped here''; END';
    CREATE TRIGGER stop BEFORE DELETE ON channeldb_kv FOR EACH ROW
        WHEN (OLD.value IS NULL AND OLD.key = 'revocation-log'::bytea)
        EXECUTE FUNCTION stop()"
if out=$(purge stopped -v delete=yes -v batch=5); then fail "did not stop"; fi
grep -q 'stopped here' <<<"$out" || fail "wrong error: $out"
[ "$(query stopped "SELECT count(*) FROM channeldb_kv WHERE key = 'revocation-log-key'::bytea")" = 0 ] ||
    fail "legacy log still present"
query stopped 'DROP TRIGGER stop ON channeldb_kv'
for tag in $old $new; do PRUNE=1 lnd $tag stopped TestPurgeVerify; done
purge stopped -v delete=yes | grep Finished
PRUNE=1 lnd $new stopped TestPurgeVerify 1

echo "== reject unexpected nested data before any batch commits"
newdb malformed
lnd $new malformed TestPurgeSetup
query malformed "
    INSERT INTO channeldb_kv (parent_id, key)
    SELECT id, int8send(99) FROM channeldb_kv WHERE key = 'revocation-log'::bytea"
rows=$(query malformed 'SELECT count(*) FROM channeldb_kv')
if out=$(purge malformed -v delete=yes -v batch=2); then fail "accepted nested data"; fi
grep -q 'unexpected revocation log contents' <<<"$out" || fail "wrong error: $out"
[ "$rows" = "$(query malformed 'SELECT count(*) FROM channeldb_kv')" ] ||
    fail "deleted rows before preflight completed"

echo "== wrapper script"
newdb wrapper
lnd $new wrapper TestPurgeSetup
wrapper() { "$here/../lnd-purge-tombstones.sh" "$@" 2>&1; }
rows=$(query wrapper 'SELECT count(*) FROM channeldb_kv')
wrapper --docker "$pg" -U postgres -d wrapper | grep -q 'Report only' ||
    fail "no report"
if wrapper --delete --docker "$pg" -U postgres -d wrapper <<<no >/dev/null; then
    fail "did not abort"
fi
[ "$rows" = "$(query wrapper 'SELECT count(*) FROM channeldb_kv')" ] ||
    fail "deleted rows without a confirmation"
wrapper --delete --docker "$pg" -U postgres -d wrapper <<<yes | grep Finished
lnd $new wrapper TestPurgeVerify 1

echo "All checks passed."
