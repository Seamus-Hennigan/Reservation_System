# 3.1 Heterogeneous integration: PostgreSQL and Redis

The system stores data in two different database engines. PostgreSQL
(`reservation_db`) is relational. Redis (`reservation_redis`) is a key-value
store. Neither engine knows the other exists. Only the application code ties
them together: [src/includes/data.php](../src/includes/data.php) on the web side
and [processor/processor.py](../processor/processor.py) on the worker side.

## Comparison

| | PostgreSQL 18 (`db`) | Redis 7 (`redis`) |
|---|---|---|
| **Data model** | Relational tables with types, keys, foreign keys, CHECK and UNIQUE constraints, triggers and views ([sql/01_schema.sql](../sql/01_schema.sql)) | Keys holding a stream (`fanfest:requests`, `fanfest:requests:dlq`), hashes (`fanfest:pending:{key}`), sets (`fanfest:attendee:{code}:pending`) and strings with a TTL (`fanfest:processor:heartbeat:*`). There is no schema: the message contract is enforced by the code ([03_message_contract.md](../Milestone_1/03_message_contract.md)). |
| **Operations** | SQL. The apps only call two functions, `request_reservation()` and `cancel_reservation_by_request()`, and read two views ([sql/04_roles.sql](../sql/04_roles.sql)) | Single commands: `XADD`, `XREADGROUP`, `XACK`, `XAUTOCLAIM`, `HSET`, `SADD`, `DEL`, `EXPIRE`. These are limited per ACL user in [docker-compose.yml](../docker-compose.yml). |
| **Consistency** | ACID. Each decision is one transaction that locks the event row. Constraints (`event_reserved_within_capacity`, `reservation_one_per_attendee_event`, `reservation_request_key_uq`) reject bad states even if the code is wrong. | Each command is atomic, but there are no constraints and no multi-key rollback. The pipelines in `enqueue()` and `finish_ok()` are batches, not transactions. |
| **Durability and recovery** | Write-ahead log, with an fsync on every commit. After a crash it replays the WAL from `db_data/`. A committed reservation survives. | AOF (`--appendonly yes --appendfsync everysec`) in `redis_data/`. On restart it replays the AOF. **Up to about 1 second of writes can be lost** if Redis or the host crashes. |
| **Role here** | The system of record: events, attendees, requests, outcomes, seats, cancellations, sign-in | Transport and short-lived state: the request queue, the dead-letter queue, "pending" marks for the status page, and processor heartbeats |

## Who owns which data

| Data | Owner (authoritative) | Written by | Copy or derived |
|---|---|---|---|
| Events, capacity, `reserved_count` | PostgreSQL | seed SQL, triggers | none |
| Request outcome (`ACCEPTED`, `REJECTED_*`) | PostgreSQL `reservation_request` | processor, via `request_reservation()` | Redis has no copy |
| Seats | PostgreSQL `reservation` | the same transaction | none |
| Cancellations | PostgreSQL `reservation_cancellation` | processor, via `cancel_reservation_by_request()` | none |
| Messages waiting to be processed | Redis stream `fanfest:requests` plus its consumer-group pending list | web (`XADD`), processor (`XACK`) | none |
| "Pending" status shown to the attendee | Redis hash `fanfest:pending:{key}` | web creates it; processor deletes it, or sets it to `failed` | a hint only; PostgreSQL wins |
| Failed messages | Redis `fanfest:requests:dlq` | processor | none |

This matches [02_data_model.md §2.4](../Milestone_1/02_data_model.md#24-ownership-of-authoritative-data).

## How a pending mark and the database result are reconciled

1. Web makes a `request_key` (UUID v4) and runs `XADD` with the payload. It then
   writes the hash `fanfest:pending:{key}` and adds the key to the attendee's
   set, both with a 7-day TTL (`enqueue()` in `data.php`).
2. The processor reads the message, then calls `request_reservation(..., key)`
   in **one PostgreSQL transaction** and commits.
3. **Only after the commit** does `finish_ok()` run `XACK`, `DEL` the pending
   hash and `SREM` the key from the attendee set.
4. The status page (`get_request_by_key()` in `data.php`) looks in
   **PostgreSQL first** (`v_web_request` by `request_key`). If it finds a row,
   that row is the answer, even if a stale pending hash is still in Redis. Only
   when there is no row does it show the Redis hash (`pending`, or `failed` if
   the processor dead-lettered the message).

Every failure between the steps ends safely:

| Stops after | State | How it is repaired |
|---|---|---|
| 1 (XADD done, hash not yet written) | The message is queued but the page has no pending mark | The processor still decides it, and the page then finds the row in PostgreSQL |
| 2 (commit done, no XACK) | The row is in PostgreSQL. The message is still in the pending list, and the hash is still there. | The page already shows the database result. After 30 s `XAUTOCLAIM` hands the message out again. `request_reservation()` sees the same `request_key` (UNIQUE) and returns the original outcome without taking a second seat. Then `finish_ok()` acks it and clears the hash. Shown in [04_incident_ric_flair.md](04_incident_ric_flair.md). |
| 3 (XACK done, DEL not done) | A stale hash | PostgreSQL wins on the status page, and the hash expires after its TTL |
| The AOF loses the last second | A message that was `XADD`ed may be gone | No seat was taken, so there is nothing to undo. The attendee sees the pending mark disappear (or it was lost too) and must request again. **This limit remains.** |

## Why one SQL transaction can't cover both

- **Two engines, two transaction managers.** A PostgreSQL `BEGIN … COMMIT`
  covers only PostgreSQL. Redis commands sent while that transaction is open
  run and take effect at once. A PostgreSQL `ROLLBACK` can't undo them.
- **Redis has no rollback.** `MULTI/EXEC` makes a batch atomic and isolated,
  but if one command fails the others still apply. There is no undo log.
- **No two-phase commit between them.** PostgreSQL supports
  `PREPARE TRANSACTION`, but Redis has no "prepare" phase and can't take part
  in XA/2PC. Without a coordinator that both engines trust, there is no atomic
  commit across them.
- **The order of the two writes always leaves a gap.** If we ack first and then
  commit, a crash in between loses the request. If we commit first and then
  ack, a crash in between delivers the message again. The design picks the
  second order (at-least-once delivery). It then makes the second delivery
  harmless with `request_key UNIQUE` (idempotency), so the result is
  effectively exactly-once **for the database**.
