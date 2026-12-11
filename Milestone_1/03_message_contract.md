# 3. Message Contract

This contract covers the messages `web` puts on the Redis stream
`fanfest:requests` and the processor consumes. It also covers the status
values attendees see and the log fields that tie everything about one
request together.

## 3.1 Transport

| Item | Value |
|---|---|
| Queue | Redis Stream `fanfest:requests` |
| Consumer group | `processors` (created by the processor with `XGROUP CREATE fanfest:requests processors 0 MKSTREAM`; `0` rather than `$`, so messages queued before the first processor started are still processed) |
| Access | Redis ACL users: `web` may only `XADD` to this stream; `processor` may read, ack and reclaim it and `XADD` to the DLQ. See TB2 in [01_architecture.md](01_architecture.md). |
| Consumer name | container hostname, e.g. `reservation_processor-1` |
| Entry format | One field, `payload`, holding a UTF-8 JSON object (below). Example: `XADD fanfest:requests MAXLEN ~ 100000 * payload '{…}'` |
| Delivery | At least once. Ack (`XACK`) only after the database transaction commits. |
| Ordering | Not guaranteed across consumers. Correctness doesn't depend on order, because the database locks per event. |
| Redelivery | Entries idle > 30 s in the pending list are reclaimed with `XAUTOCLAIM`. |
| Dead letter | After 5 deliveries, or on a validation failure: `XADD fanfest:requests:dlq * payload <original> error <code> stream_id <id>`, then `XACK` the original. |
| Max payload size | 4 KiB (larger payloads are rejected by `web` and dead-lettered by the processor) |

## 3.2 Identifiers

| Identifier | Type / format | Created by | When | Purpose |
|---|---|---|---|---|
| `request_key` | UUID v4, lower-case, 36 chars | `web`, when it renders the form (`new_request_key()`) | Before submit; a retry of the same form re-sends the same key | **Idempotency key and correlation id.** One logical user action = one key, whatever the retries or redeliveries. Stored in `reservation_request.request_key` (unique). |
| `stream_id` | Redis entry id `<ms>-<seq>`, e.g. `1765134292123-0` | Redis on `XADD` | Once per enqueue | Identifies one queued copy of a message; used for `XACK` and in logs. |
| `request_id` | `bigint` | PostgreSQL identity | When the processor's transaction commits | Database id of the decided request. Shown to users as `REQ-<n>`. |
| `target_request_id` | `bigint` | Copied by `web` from the request being cancelled | Cancel messages only | Which accepted request's seat to give back. |
| `attendee_code` | `^(FAN\|TST)-[0-9]{4}$` | Seed data / operator | — | Who is asking. |
| `event_code` | `^[A-Z0-9-]{3,20}$` | Seed data / operator | — | Which event. |

Internal ids (`event_id`, `attendee_id`, `reservation_id`) never appear in
messages.

## 3.3 Message types

### `reservation.requested`

```json
{
  "schema_version": 1,
  "type": "reservation.requested",
  "request_key": "3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55",
  "attendee_code": "FAN-0007",
  "event_code": "FF-HEAT-WP",
  "channel": "web",
  "submitted_at": "2026-12-07T19:04:52.123Z",
  "producer": "web"
}
```

### `reservation.cancel_requested`

```json
{
  "schema_version": 1,
  "type": "reservation.cancel_requested",
  "request_key": "b8e2d4f0-1a3c-4d5e-8f70-6a9b2c3d4e5f",
  "attendee_code": "FAN-0007",
  "target_request_id": 1042,
  "channel": "web",
  "submitted_at": "2026-12-07T19:10:03.481Z",
  "producer": "web"
}
```

### Fields

| Field | Type | Required | Validation (`web` before `XADD`, processor again after reading) |
|---|---|---|---|
| `schema_version` | integer | yes | Must equal `1`. Unknown versions → DLQ `unsupported_version`. |
| `type` | string | yes | `reservation.requested` or `reservation.cancel_requested`. Else → DLQ `unknown_type`. |
| `request_key` | string (UUID v4) | yes | `^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`. Must be new for each user action; a cancel uses a **different** key from the request it cancels. |
| `attendee_code` | string | yes | `web` takes it from the signed-in session, never from a form field. Trimmed, upper-cased, then `^(FAN\|TST)-[0-9]{4}$`. Existence and `is_active` are checked by the database, not the message. |
| `event_code` | string | `requested` only | `^[A-Z0-9-]{3,20}$`. `web` takes it from the event the user picked (by id), never from free text. Existence and open/closed are checked by the database. |
| `target_request_id` | integer | `cancel_requested` only | 1 ≤ n ≤ 2⁶³−1. `web` only sends it for a request whose status is `confirmed` and whose `attendee_code` matches. The database checks both again. |
| `channel` | string | yes | One of `web`, `mobile`, `kiosk`, `load_test` (same as the DB `CHECK`). |
| `submitted_at` | string (RFC 3339, UTC, ms) | yes | Parseable; not more than 5 min in the future. Stored as `requested_at`. Informational only: the **database** clock and row lock decide who gets the last seat, not this timestamp. |
| `producer` | string | yes | `web` (or `load_test` tool). Logged only. |

Rules for both sides:

- Unknown extra fields are **ignored** (forward-compatible). Missing required
  fields or wrong types → DLQ `invalid_payload`.
- Messages carry **no decisions**. There is no status, seat number or price
  field. If one is added by mistake, it is ignored.
- No personal data beyond `attendee_code` (no names or emails), so the queue
  and logs hold the minimum.

## 3.4 What the processor does with each message

| Message | Database call (one transaction) | On success |
|---|---|---|
| `reservation.requested` | `SELECT * FROM request_reservation(attendee_code, event_code, channel, submitted_at, request_key)` | `XACK`, `DEL fanfest:pending:{request_key}`, `SREM fanfest:attendee:{code}:pending {request_key}` |
| `reservation.cancel_requested` | `SELECT * FROM cancel_reservation_by_request(target_request_id, attendee_code, request_key)` | same |

`cancel_reservation_by_request()` returns one row with `outcome`:

| Cancel `outcome` | Meaning | Seat |
|---|---|---|
| `CANCELLED` | Seat released now (or this same cancel `request_key` was already applied: same answer again) | Released |
| `ALREADY_CANCELLED` | That request's seat was released earlier | Unchanged |
| `REJECTED_NOT_OWNER` | `target_request_id` belongs to another attendee | Unchanged |
| `REJECTED_NOT_ACCEPTED` | The target request was rejected, so it never held a seat | Unchanged |

| Database result | Processor action | Retry? |
|---|---|---|
| Row returned (any outcome) | Ack; log `request.decided` with `outcome` | No. A rejection is a valid final answer. |
| `P0002 no_data_found` (unknown attendee, event or target request) | DLQ `unknown_reference`; set pending `status=failed` | No |
| `23xxx` integrity error | DLQ `integrity_error`; set `status=failed` | No |
| Connection error, serialization failure, timeout | Don't ack; log `request.retry` | Yes, via redelivery, up to 5 deliveries |

## 3.5 Status values

These are the `status` values the attendee sees, and where each one comes from.
The database row always wins: Redis is checked only if the database has no row
for the `request_key`.

| Status | Source | Meaning for the attendee | Seat held? | Final? |
|---|---|---|---|---|
| `pending` | Redis `fanfest:pending:{key}` | Request received and queued, not decided yet. | **No** | No |
| `confirmed` | DB `v_web_request` (outcome `ACCEPTED`, seat row exists) | Seat reserved. | Yes | Until cancelled |
| `rejected` | DB (`outcome` ≠ `ACCEPTED`) | No seat. `reason` says why (table below). | No | Yes |
| `cancellation_requested` | Redis (cancel message queued for a confirmed request) | Cancel received, not processed yet. | **Yes, still held** | No |
| `cancelled` | DB (outcome `ACCEPTED`, seat row gone) | Seat returned to the event; history kept. | No | Yes |
| `failed` | Redis (set by processor on DLQ) | Couldn't be processed. Nothing was reserved or changed. The user may submit again. | No | Yes |

| `request_outcome` (DB) | Web `status` | `reason` text (from `outcome_detail`) |
|---|---|---|
| `ACCEPTED` | `confirmed` | — (detail "Seat 3 of 30" is logged, not shown as a reason) |
| `REJECTED_CAPACITY` | `rejected` | `Event full (16/16)` |
| `REJECTED_DUPLICATE` | `rejected` | `Attendee already holds a reservation for this event` |
| `REJECTED_REGISTRATION_CLOSED` | `rejected` | `Registration for this event is closed` |
| `REJECTED_ATTENDEE_INACTIVE` | `rejected` | `Attendee account is inactive` |

Pending hash `fanfest:pending:{request_key}` (TTL 7 days): `status`, `type`,
`attendee_code`, `event_code` or `target_request_id`, `submitted_at`,
`stream_id`, and `error` (only when `failed`).

## 3.6 Connecting logs to one request

Every component writes **one JSON object per line**, and every line about a
request includes `request_key`. That one value links the browser's action, the
queue entry, the processor's work and the database row.

| Field | Type | Present in | Notes |
|---|---|---|---|
| `ts` | RFC 3339 UTC | all | |
| `level` | `info` / `warn` / `error` | all | |
| `component` | `web` / `processor` | all | |
| `event` | string | all | `request.received`, `request.invalid`, `request.enqueued`, `request.enqueue_failed`, `request.consumed`, `request.decided`, `request.retry`, `request.dead_lettered`, `request.acked`; web sign-in lines: `auth.signed_in`, `auth.sign_in_failed` (with `outcome`, never the login or password), `auth.signed_out` |
| `request_key` | UUID | all request lines | **Correlation id** |
| `type` | message type | all request lines | |
| `stream_id` | Redis id | after enqueue | Links the redeliveries of one entry |
| `delivery_count` | int | processor | From `XPENDING`/`XAUTOCLAIM`; >1 means redelivery |
| `consumer` | string | processor | Which replica handled it |
| `request_id` | bigint | after decision | Links to the DB row |
| `outcome` | `request_outcome` | `request.decided` | |
| `attendee_code`, `event_code` | string | request lines | |
| `duration_ms` | int | `request.decided` | Queue-to-commit time |
| `http_status`, `client_ip` | | web | |

Where each piece is recorded:

- **web**: application log via `error_log()` → `./logs/error.log`. The Apache
  access log also contains the key, because the status URL is
  `/status.php?key={request_key}`.
- **processor**: stdout, read with `docker compose logs processor`.
- **Redis**: `stream_id` ↔ `request_key` in the entry payload and the pending hash.
- **PostgreSQL**: `reservation_request.request_key` and `request_id`; the processor
  sets `application_name = 'fanfest-processor/{consumer}'`, so server-side
  errors show which replica ran them.

### Example: following one request

```text
# web
{"ts":"2026-12-07T19:04:52.125Z","level":"info","component":"web","event":"request.enqueued","request_key":"3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55","type":"reservation.requested","attendee_code":"FAN-0007","event_code":"FF-HEAT-WP","stream_id":"1765134292125-0","http_status":303}
# processor
{"ts":"2026-12-07T19:04:52.140Z","level":"info","component":"processor","event":"request.consumed","request_key":"3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55","stream_id":"1765134292125-0","delivery_count":1,"consumer":"reservation_processor-1"}
{"ts":"2026-12-07T19:04:52.152Z","level":"info","component":"processor","event":"request.decided","request_key":"3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55","stream_id":"1765134292125-0","request_id":1043,"outcome":"ACCEPTED","duration_ms":27}
{"ts":"2026-12-07T19:04:52.153Z","level":"info","component":"processor","event":"request.acked","request_key":"3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55","stream_id":"1765134292125-0"}
```

```bash
# All log lines for one request, from every container
KEY=3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55
grep -h "$KEY" logs/*.log; docker compose logs processor | grep "$KEY"
```

```sql
-- The authoritative record for the same request
SELECT * FROM fanfest.v_request_log rl
JOIN fanfest.reservation_request rr USING (request_id)
WHERE rr.request_key = '3f1c9a7e-5b2d-4e8a-9c61-0d4b7a2e1f55';
```

If a message was redelivered, the logs show two `request.consumed` lines
with the same `request_key` and `stream_id` and `delivery_count` 1 then 2,
but only one database row, because `request_key` is unique.
