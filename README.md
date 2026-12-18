# lnd-purge-tombstones

A `psql` script that deletes the leftover state of closed channels from an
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

This script removes them in short transactions of 250,000 rows.

## Requirements

- lnd v0.21.x or v0.22.0 with `db.backend=postgres`. SQLite is not supported.
  bbolt and etcd don't leave this data behind.
- `psql`, and a role that may delete from `channeldb_kv`. lnd's own database role
  works.

## Usage

### 1. Report

Writes nothing to lnd's tables.

```bash
psql "$DSN" -X -f lnd-purge-tombstones.sql
```

`$DSN` is the value of `db.postgres.dsn` in `lnd.conf`. With Postgres in Docker:

```bash
docker exec -i <container> psql -X -U <user> -d <database> < lnd-purge-tombstones.sql
```

Example output (shortened):

```
Channel buckets by state:
           state           | channels
---------------------------+----------
 keep: close still pending |        2
 open                      |        4
 purge                     |        6

Closed channels that can be purged:
   channel_point   |   peer    |  rows
-------------------+-----------+---------
 e98cc59e...b681:5 | 031df1... | 2000011
 e98cc59e...b681:6 | 031df1... |  750011
```

Check that `open` matches the number of channels you expect: active, inactive
and pending open channels, plus channels that are closing but whose closing
transaction lnd has not yet processed.

### 2. Delete

1. Stop lnd and everything else that uses the same database. Make sure nothing
   restarts it automatically. The script refuses to delete while another session
   is connected, and checks again before every batch.
2. Take a backup. **Only ever restore it if lnd has not run since.** Starting lnd
   with an outdated channel database can cost you the funds in your channels.
3. Run:

   ```bash
   psql "$DSN" -X -v delete=yes -f lnd-purge-tombstones.sql
   ```

   Don't use `psql -1`: the script commits after every batch and fails inside an
   outer transaction, without deleting anything.
4. Start lnd and check `lncli listchannels`, `pendingchannels` and
   `closedchannels`.
5. Clean up the dead rows. This can run while lnd is up:

   ```sql
   VACUUM (ANALYZE) channeldb_kv;
   ```

   This makes the space reusable for Postgres. The files themselves only shrink
   with `VACUUM FULL` (lnd stopped, needs free space for a full copy of the
   table) or `pg_repack`.

The batch size can be changed with `-v batch=100000`.

In a local test, deleting 2.75 million synthetic rows took 39 seconds. Expect a
different speed on a real database.

### Interrupting

The script can be stopped and started again at any time. Every batch is its own
transaction, and lnd ignores channels that are marked closed.

One exception: with `db.prune-revocation=true`, lnd may run an optional migration
that reads every channel bucket, closed or not. If you use that option, let the
script finish before you start lnd.

### Before or after upgrading to v0.22.0?

Both orders are tested. Doing it before the upgrade, and starting the old version
once in between, means changing only one thing at a time.

## What is deleted

A channel bucket is deleted only if **both** are true:

- the outpoint index says the channel is closed, and
- its close summary says the close is fully resolved (`IsPending` is false).

Everything else is kept, including anything the script can't read.

| Data | |
| --- | --- |
| `open-chan-bucket` → node → chain → channel, with its revocation log | deleted |
| Open channels, and closes that are still pending | kept |
| `outpoint-bucket` (the "closed" marker) | kept |
| `closed-chan-bucket` (close summaries) | kept |
| `historical-chan-bucket` | kept |
| `fwd-packages` of closed channels | kept |
| Empty node and chain buckets | kept |

On bbolt, lnd deletes the same channel bucket itself when the channel closes
(`closeChannelSync` in `channeldb/channel.go`), along with the forwarding
packages, and does not wait for the close to be resolved.

## Tests

```bash
test/run.sh               # postgres:18
test/run.sh postgres:16
```

Needs Docker, Git and Go. It builds lnd's `channeldb` package from the v0.21.8
and v0.22.0 tags, writes channels with it into a throwaway Postgres, runs the
script and reads everything back through lnd's code. It covers:

- purging before and after the upgrade from v0.21.8 to v0.22.0
- open, closed, pending and historical channels being unchanged afterwards
- the report not changing anything
- refusing to delete while another session is connected
- starting with `db.prune-revocation` after an interrupted run

**Not covered:** a complete lnd daemon, a real node's database, and Postgres
versions other than 16 and 18.

## License

MIT
