# lnd-purge-tombstones

A script that removes revocation logs of fully resolved channels from an
[lnd](https://github.com/lightningnetwork/lnd) Postgres database.

> **Unofficial.** Not part of lnd and not endorsed by Lightning Labs. It
> permanently deletes data from a Lightning node's database. Read the script and
> run the report first. Use at your own risk.

## Why

Since v0.21, lnd on Postgres and SQLite no longer deletes a channel's data when
the channel closes. It marks the channel as closed in the outpoint index and
leaves the channel bucket, including the whole revocation log, on disk
([#10780](https://github.com/lightningnetwork/lnd/pull/10780)). That avoids a
huge cascading delete that could stall a node for many minutes.

The data is meant to be reclaimed by a future native SQL migration of the channel
state. v0.22.0 does not include that migration, so the rows stay. They take up
disk space, and lnd still walks over the closed channels in every full channel
scan ([#11476](https://github.com/lightningnetwork/lnd/issues/11476)).

This script reclaims space from the revocation logs in batches of 250,000
entries. It leaves the channel buckets in place, so full channel scans still
visit them. This preserves the metadata linking channels to forwarding packages
for a future cleanup. Compatibility with future migrations is untested.

## Requirements

- lnd v0.21.x or v0.22.0 with `db.backend=postgres`. SQLite is not supported.
  bbolt and etcd don't leave this data behind.
- `bash`, and `psql` on the machine that runs the script. With `--docker`, the
  `psql` inside the container is used instead.
- A database role that may delete from `channeldb_kv`. lnd's own role, the one in
  `db.postgres.dsn`, works.

### Which user to run it as

Run it as the Linux user that lnd runs as. Root is not needed. The user only has
to be able to read `lnd.conf` and this directory; what the script may do in the
database depends on the database role.

```bash
sudo -u lnd -H ./lnd-purge-tombstones.sh
```

`-H` makes `~/.lnd/lnd.conf` point to that user's home. As root the script would
look in `/root/.lnd/lnd.conf`, so pass `--lnd-conf` in that case. `--docker` needs
a user that may run `docker`.

## Usage

### 1. Report

Writes nothing to lnd's tables.

```bash
git clone https://github.com/warioishere/lnd-purge-tombstones
cd lnd-purge-tombstones
./lnd-purge-tombstones.sh
```

It connects with `db.postgres.dsn` from `~/.lnd/lnd.conf`. Other ways to connect:

```bash
./lnd-purge-tombstones.sh --lnd-conf /path/to/lnd.conf
./lnd-purge-tombstones.sh "postgres://user:pass@host:5432/db"
./lnd-purge-tombstones.sh --docker <container> -U <user> -d <database>
```

Example output (shortened):

```
Channel buckets by state:
           state           | channels
---------------------------+----------
 keep: close still pending |        2
 open                      |        4
 resolved                  |        6

Revocation logs of resolved channels:
   channel_point   |   peer    |  rows   | invalid_entries
-------------------+-----------+---------+-----------------
 e98cc59e...b681:5 | 031df1... | 2000001 | 0
 e98cc59e...b681:6 | 031df1... |  750001 | 0
```

Check that `open` matches the number of channels you expect: active, inactive
and pending open channels, plus channels that are closing but whose closing
transaction lnd has not yet processed.

### 2. Delete

1. Stop lnd and everything else that uses the same database. Make sure nothing
   restarts it automatically. The script refuses to delete while another session
   is connected, and checks again before every batch. These checks cannot
   block new connections. Keep lnd stopped until the purge finishes.
2. Take a backup. **Only ever restore it if lnd has not run since.** Starting lnd
   with an outdated channel database can cost you the funds in your channels.
3. Run:

   ```bash
   ./lnd-purge-tombstones.sh --delete
   ```

   It recomputes the targets after you type `yes`. Put
   `--delete` before the connection options.
4. Start lnd and check `lncli listchannels`, `pendingchannels` and
   `closedchannels`.
5. Clean up the dead rows. This can run while lnd is up:

   ```sql
   VACUUM (ANALYZE) channeldb_kv;
   ```

   This makes the space reusable for Postgres. The files themselves only shrink
   with `VACUUM FULL` (lnd stopped, needs free space for a full copy of the
   table) or `pg_repack`.

### Without the wrapper

The shell script only runs `lnd-purge-tombstones.sql`, which also works alone:

```bash
psql "$DSN" -X -f lnd-purge-tombstones.sql                 # report
psql "$DSN" -X -v delete=yes -f lnd-purge-tombstones.sql   # delete, doesn't ask
```

Add `-v batch=100000` to change the batch size. Don't use `psql -1`: the script
commits after every batch and fails inside an outer transaction, without deleting
anything.

### Interrupting

Each batch commits independently. If a purge stops early, keep lnd offline
and rerun the script to completion before starting lnd. This is especially
important with `db.prune-revocation=true`, which can read partially purged
logs. Completed logs disappear from the report. A resolved channel can
remain in the state counts even when it has no logs left.

### Before or after upgrading to v0.22.0?

Both orders are tested. Doing it before the upgrade, and starting the old version
once in between, means changing only one thing at a time.

## What is deleted

Only the `revocation-log` and legacy `revocation-log-key` buckets and their
entries are removed. The report counts the entries and their bucket rows.
A channel qualifies when all these checks pass.

- The outpoint index marks it closed.
- Its close summary matches the funding outpoint, chain and peer, and
  `IsPending` is false.
- A historical channel bucket exists for that outpoint.

The script checks fixed fields in the summary and does not decode the entire
archive. An unexpected nested bucket or a key other than an eight-byte height
inside a target log aborts the purge before the first deletion.

All other records stay in place, including the channel bucket, commitments,
revocation state, unknown sibling buckets, historical channel, outpoint index,
close summary and forwarding packages. The historical snapshot does not
include the full revocation log. Purging permanently removes that history.

## Tests

```bash
test/run.sh               # postgres:18
test/run.sh postgres:17   # any other version
```

Needs Docker, Git and Go. It builds lnd's `channeldb` package from the v0.21.8
and v0.22.0 tags, writes channels with it into a throwaway Postgres, runs the
script and reads everything back through lnd's code. It covers:

- purging before and after the upgrade from v0.21.8 to v0.22.0
- open, closed, pending and historical channels being unchanged afterwards
- the report not changing anything
- refusing to delete while another session is connected
- starting with `db.prune-revocation` after an interrupted run
- the shell script not deleting anything without a typed `yes`

The suite also compares every retained row, including forwarding packages
and unknown sibling buckets, and verifies that a second run deletes nothing.

**Not covered:** a complete lnd daemon and a real node's database.

## License

MIT
