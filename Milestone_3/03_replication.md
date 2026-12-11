# 3.3 Replication, backup and persistence

Demo: [tests/m3/replication.sh](../tests/m3/replication.sh) with the override
[docker-compose.replica.yml](../docker-compose.replica.yml). Output from the
run on 2026-12-11: [tests/m3/replication_results.txt](../tests/m3/replication_results.txt).

```bash
bash tests/m3/replication.sh
```

## What the demo showed (run 2026-12-11, result PASS)

| Step | Observed |
|---|---|
| Replica started | `role:slave`, `master_link_status:up`; the primary showed `connected_slaves:1` |
| Labeled keys written on the primary | `WAIT 1 2000` returned 1, so the replica acknowledged them. Offsets were 588 on both, so lag was 0 bytes. |
| Read on the replica | `GET`, `HGETALL` and `XRANGE` returned the same values. `DBSIZE` was 6 on both: the replica copies **every** key, including the live queue. |
| Primary stopped | The replica showed `master_link_status:down` but still returned the test keys and `XLEN fanfest:requests` = 6 (stale reads) |
| Write on the replica | Refused (`NOPERM`; the replica's own user is read-only, and `replica-read-only yes` is set) |
| Primary started again | The link came back `up`. The test keys and the replica were then removed. |

Nothing promotes the replica. Web and the processor are still configured
with `REDIS_HOST: redis`. While the primary was down, nothing could be queued.
This is a demo of copying data, **not** of failover.

## Replication vs backup vs persistence

| | What it is | Protects against | Doesn't protect against |
|---|---|---|---|
| **Persistence** | The same server writes its data to its own disk: the Redis AOF in `redis_data/`, the PostgreSQL WAL and data files in `db_data/` | A process or container restart (tested in [restart_tests.sh](../tests/m3/restart_tests.sh)) | Losing the disk or host. In Redis, up to about 1 s of writes (`appendfsync everysec`). |
| **Replication** | A second live server keeps a copy, updated continuously (here: Redis `replicaof`) | The primary *process* failing: you can still read, and you could promote the replica | Bad writes: a `DEL` or `FLUSHALL` is copied to the replica within milliseconds. Logical errors spread. |
| **Backup** | A point-in-time copy kept separately (for example `pg_dump`, or a copy of `dump.rdb` or the AOF stored somewhere else) | Mistakes and corruption: you can go back to yesterday | Anything since the last backup. It needs a restore, so there is downtime. |

This project has persistence. Replication exists only as this demo. **No backup
job exists.**

## Lag and stale reads

Redis replication is **asynchronous**. The primary answers the client first,
then streams the write to the replica. Lag is the difference between
`master_repl_offset` (primary) and `slave_repl_offset` (replica). It was 0 in
the demo because the load was tiny and both are on one host. Under load, or
over a slow network, the replica runs behind, and a read there can return an
old value: a stale read. For example, a pending mark the processor has
already deleted. `WAIT n ms` lets a client wait until n replicas have the
write. It doesn't make Redis strongly consistent: if the primary crashes, a
write that wasn't acknowledged by the replica is lost. Once the primary was
stopped, every read from the replica was stale by definition. It kept serving
them only because `replica-serve-stale-data yes` is set.

For this system, stale reads are harmless for display, because the status
page asks PostgreSQL first ([01_heterogeneous_integration.md](01_heterogeneous_integration.md)).
They would be unsafe for the queue. A processor that reads from a replica
can't `XACK` there (it is read-only), and it can see messages that a failed
primary never sent on.

## Why Redis replication doesn't copy PostgreSQL

The Redis replica speaks the Redis replication protocol: a full RDB snapshot,
then the stream of Redis write commands. It knows nothing about PostgreSQL. The
two engines share no log, no protocol and no transaction manager. The records
that matter (requests, outcomes, seats) are only in PostgreSQL, so after a
host loss, the Redis replica would have the queue and pending marks but **no
confirmed reservations**. Copying PostgreSQL needs PostgreSQL's own
mechanisms: streaming replication of the WAL to a standby
(`primary_conninfo`), logical replication, or `pg_basebackup` plus WAL
archiving. None of these is set up in this project.

## Why a second container on the same host doesn't protect against host failure

`reservation_redis_replica` runs on the same machine, the same Docker engine,
the same kernel, the same disk and the same power supply as `reservation_redis`.
A disk failure, a kernel panic, a power cut, a `docker` daemon crash or a
deleted host takes out **both at once**. It only protects against the one
process failing, which a restart already handles. Real protection needs the
replica (and backups) on **another host**, ideally in another failure domain
(rack, building, region), plus a way to fail over (Redis Sentinel or Cluster,
or the clients pointed at the new primary).

## Finding from the restart test: the AOF doesn't replay MULTI/EXEC blocks

While running [restart_tests.sh](../tests/m3/restart_tests.sh) on 2026-12-11,
the Redis log during AOF loading showed, many times:

```
== CRITICAL == This server is sending an error to its AOF-loading-client: '-NOPERM ACLs rules changed between the moment the transaction was accumulated and the EXEC call. ...' after processing the command 'exec'
```

Redis 7.4.12 writes the effects of `XREADGROUP` (consumer-group position and
pending list) to the AOF as `MULTI … EXEC` blocks. These blocks failed on
reload, so after the restart:

- the delivered-but-unacked probe message disappeared from its pending list
  (the restart test reports `pending message: MISSING` after the Redis restart)
- the `processors` group's last-delivered id went back, and the processor
  **read 7 old, already processed entries again**, including the test's
  confirmed request. `request_key` UNIQUE absorbed them: the same
  `request_id` came back, and the seats stayed at 1/5.

Stream entries themselves (`XADD`), hashes and plain keys did survive. The
likely cause is the ACL setup (the `default` user is limited to `+ping`), but
this is **not yet confirmed**, and the configuration was left unchanged. Until
it is fixed, a Redis restart means redelivery, which idempotency makes safe for
PostgreSQL, rather than a clean resume. Any side effect outside PostgreSQL
would repeat.
