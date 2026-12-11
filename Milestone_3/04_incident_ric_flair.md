# 3.4 Incident "Ric Flair": processor stops after COMMIT, before XACK

**Script:** [tests/m3/incident.sh](../tests/m3/incident.sh).
**Output of the passing run on 2026-12-11:** [tests/m3/incident_results.txt](../tests/m3/incident_results.txt).

```bash
bash tests/m3/incident.sh
```

## The failure

`handle()` in [processor/processor.py](../processor/processor.py) does three
things in order:

1. `decide_request()`: one PostgreSQL transaction, then **COMMIT**
2. log `request.decided`
3. `finish_ok()`: `XACK`, then `DEL fanfest:pending:{key}` and `SREM` from the attendee set

If the processor dies between 1 and 3, the seat is committed, but Redis still
lists the message as delivered and unacknowledged. Redis can't know the
database already has the result (see
[01_heterogeneous_integration.md](01_heterogeneous_integration.md)).

## How it is reproduced

Killing the container "right after a commit" is a race, because the gap is
under a millisecond. The script makes it land exactly in the gap every time,
without changing any code or configuration:

| Step | Action | Why |
|---|---|---|
| 1 | Hold `SELECT … FOR UPDATE` on the test event for 6 s | The processor reads the message, then waits *inside* `request_reservation()` on the event lock (`pg_stat_activity` shows `Lock/transactionid`) |
| 2 | `CLIENT PAUSE 30000 WRITE` on Redis | Redis holds every write command, including `XACK`, `DEL` and `SREM`, without running it |
| 3 | Release the lock | The processor COMMITs, logs `request.decided`, sends `XACK` and blocks |
| 4 | `docker kill reservation_processor` (SIGKILL) | The crash, after COMMIT and before XACK |
| 5 | `CLIENT UNPAUSE` | The dead client's held XACK is dropped with its connection. The script checks this with `XPENDING`. |
| 6 | Start the processor | After 30 s idle, `XAUTOCLAIM` reclaims the message |

## Timeline (run of 2026-12-11, result PASS)

Taken from the script output and the processor log (`docker compose logs processor`).
Request key `4ee96479-347c-43e7-b4a3-661c683d4d64`, stream id `1796966045439-0`,
test event `TST-M3-INC-D2FD` (capacity 5). All times are UTC.

| Time | Component | What happened |
|---|---|---|
| 05:14:05.380 | db | Test lock taken on the event |
| 05:14:05.666 | web | `XADD fanfest:requests` id `1796966045439-0`; pending hash `status=pending` (same commands as `enqueue()` in `data.php`, as Redis user `web`) |
| 05:14:05.686 | processor | `request.consumed`, delivery 1; now waiting for the event lock |
| 05:14:05.821 | redis | `CLIENT PAUSE 30000 WRITE` |
| 05:14:09.961 | db | Test lock released |
| 05:14:10.050 | processor / db | `request.decided` REQ-170 ACCEPTED: **committed** (`requested_at` and `reserved_at` show 05:14:05.383, because `request_reservation()` sets both from the message's `submitted_at`, not from the commit time) |
| 05:14:10.345 | processor | **SIGKILL** while its XACK is held |
| 05:14:12.401 | redis | `CLIENT UNPAUSE` |
| 05:14:13.515 | redis | `XPENDING`: id `1796966045439-0`, consumer `reservation_processor-1`, idle 8015 ms, **deliveries 1, not acked**. Pending hash still `pending`. Seats 1/5, 1 row for the key. |
| 05:14:13.852 | processor | Container running again |
| 05:14:39.333 | processor | `request.consumed`, **delivery 2**: reclaimed by `XAUTOCLAIM` (idle > 30 s) |
| 05:14:39.344 | processor / db | `request_reservation()` finds the same `request_key`. It returns the **original** REQ-170 ACCEPTED and inserts nothing. |
| 05:14:39.344 | processor / redis | `request.acked`; the pending hash is deleted |

What the attendee would see: by the code, the status page shows **Confirmed**
from the commit onward, because `get_request_by_key()` reads `v_web_request` in
PostgreSQL before it looks at the stale pending hash. **Not attempted:** the
browser wasn't checked during the run (the test attendee has no sign-in).

## Checks (all PASS in that run)

| Check | Value |
|---|---|
| `reservation_request` rows for the key | 1 |
| `reservation` rows for the event | 1 |
| `event.reserved_count` | 1 |
| `request_id` returned on redelivery | 170 (same as the first) |
| Message still pending in the group | 0 |
| Pending hash still in Redis | 0 |

## Why there was no double booking

- **At-least-once delivery:** XACK only after COMMIT, so a crash can only
  cause a *redelivery*, never a lost decision.
- **Idempotency in the database:** `reservation_request.request_key` is
  UNIQUE, and `request_reservation()` first looks up the key and returns the
  stored outcome ([sql/01_schema.sql](../sql/01_schema.sql)).
- **Second guard:** `reservation_one_per_attendee_event` and
  `event_reserved_within_capacity` would reject a second seat even if the
  lookup were missing.

## The remaining limits

1. **Delay:** the reclaim waits for `RECLAIM_IDLE_MS` = 30 s, about 26 s in
   this run. Until then the message sits in the pending list, and the Redis
   pending hash is stale. This is harmless only because the status page reads
   PostgreSQL first. Any client that trusted Redis alone would show "Pending"
   for a confirmed seat.
2. **Idempotency covers PostgreSQL only.** Anything the processor did outside
   the database before the crash would run twice on redelivery, such as an
   email or the notification worker in Add-on 2 (not built). Each such side
   effect needs its own idempotency key or an outbox table written in the
   same transaction.
3. **Repeated crashes go to the DLQ.** After `MAX_DELIVERIES` = 5, the message
   is dead-lettered and its pending hash is set to `failed`, even if the seat
   was committed on the first try. PostgreSQL still wins on the status page,
   but the DLQ entry would mislead an operator.
4. **Redis restarts redeliver too.** The restart test found that consumer-group
   state recorded by `XREADGROUP` isn't replayed from the AOF (see
   [03_replication.md](03_replication.md#finding-from-the-restart-test-the-aof-doesnt-replay-multiexec-blocks)).
   After a Redis restart, already processed entries are read again. The same
   idempotency absorbs them.
5. **Lost before processing:** if Redis crashes (not a clean stop), up to about
   1 s of `XADD`s can be lost (`appendfsync everysec`). Nothing was committed
   for those requests, so there is nothing to undo. The attendee has to send
   the request again.
