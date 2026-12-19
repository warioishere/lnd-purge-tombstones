#!/usr/bin/env bash
# Runs lnd-purge-tombstones.sql. See usage below and README.md.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: lnd-purge-tombstones.sh [--delete] [--lnd-conf FILE | --docker CONTAINER] [psql arguments]

Without --delete it only shows what would be deleted. With --delete it shows
the same report and asks before deleting. Stop lnd first and disable automatic restarts until the purge finishes.

  ./lnd-purge-tombstones.sh                       connect as lnd.conf says
  ./lnd-purge-tombstones.sh --lnd-conf /path/lnd.conf
  ./lnd-purge-tombstones.sh "postgres://user:pass@host:5432/db"
  ./lnd-purge-tombstones.sh --docker postgres -U lnd -d lnd

The default for --lnd-conf is ~/.lnd/lnd.conf.
USAGE
}
die() { echo "Error: $*" >&2; exit 1; }

delete=no
conf=$HOME/.lnd/lnd.conf
psql=(psql)
sql=$(cd "$(dirname "$0")" && pwd)/lnd-purge-tombstones.sql

while [ $# -gt 0 ]; do
    case $1 in
        -h | --help) usage; exit 0 ;;
        --delete) delete=yes; shift ;;
        --lnd-conf) conf=${2:?--lnd-conf needs a file}; shift 2 ;;
        --docker)
            psql=(docker exec -i "${2:?--docker needs a container}" psql)
            shift 2 ;;
        *) break ;;
    esac
done

# Options after the first psql argument would reach psql and not this script.
for arg in "$@"; do
    case $arg in
        --delete | --lnd-conf | --docker) die "$arg must come first" ;;
    esac
done

[ -r "$sql" ] || die "$sql is missing, keep both files together"
command -v "${psql[0]}" >/dev/null || die "${psql[0]} is not installed"

if [ $# -eq 0 ]; then
    [ "${psql[0]}" = psql ] ||
        die "--docker needs psql arguments, for example: -U lnd -d lnd"
    [ -r "$conf" ] || die "cannot read $conf, see --help"
    dsn=$(sed -nE 's/^[[:space:]]*db\.postgres\.dsn[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p' \
        "$conf" | tail -1)
    dsn=${dsn#\"}
    dsn=${dsn%\"}
    [ -n "$dsn" ] || die "no db.postgres.dsn in $conf"
    set -- "$dsn"
fi

"${psql[@]}" -X "$@" <"$sql"
[ "$delete" = yes ] || exit 0

echo
echo "Only the listed revocation logs will be deleted permanently. Keep lnd stopped and automatic restarts disabled until completion."
read -r -p 'Type "yes" to continue: ' answer || true
[ "$answer" = yes ] || die "aborted, nothing was deleted"

"${psql[@]}" -X -v delete=yes "$@" <"$sql"
