# 1. Architecture

Campus Fan Fest is a seat reservation system for fictional campus events.
Attendees request or cancel a seat in a web page. The request goes onto a queue,
and a background processor decides it against the database. The database is
the single source of truth for who holds a seat.

## 1.1 Overview

```mermaid
flowchart LR
    subgraph Z0["Zone 0: Untrusted (attendee's machine)"]
        B["Browser"]
    end

    subgraph Z1["Zone 1: Edge (compose network: frontend)"]
        W["web<br/>reservation_web<br/>PHP 8.4 + Apache"]
    end

    subgraph Z2["Zone 2: Internal (compose network: backend, no host ports except admin)"]
        R[("redis<br/>reservation_redis<br/>Redis 7 Streams")]
        P["processor<br/>reservation_processor<br/>Python 3 worker"]
        D[("db<br/>reservation_db<br/>PostgreSQL 18")]
    end

    subgraph Z3["Zone 3: Operator (host machine)"]
        A["Init_DB.py / psql<br/>(admin)"]
    end

    B -- "HTTP :8888 → :80<br/>GET pages, POST forms" --> W
    W -- "RESP redis:6379<br/>XADD request messages<br/>HSET/SADD pending status" --> R
    W -- "PostgreSQL wire db:5432<br/>SELECT views (read-only role)" --> D
    P -- "RESP redis:6379<br/>XREADGROUP / XACK / XAUTOCLAIM<br/>SET heartbeat, DEL pending" --> R
    P -- "PostgreSQL wire db:5432<br/>EXECUTE request_reservation()<br/>EXECUTE cancel function" --> D
    A -- "PostgreSQL wire 127.0.0.1:5432<br/>DDL + seed (owner role)" --> D
```

Every arrow points from the side that opens the connection. No component
connects into the web container except the browser. The processor pulls work
from Redis; nothing pushes work to it.

## 1.2 Components

| Service (compose name) | Container | Image | Responsibility | Listens on | Connects to |
|---|---|---|---|---|---|
| `web` | `reservation_web` | `php:8.4-apache` (+ `pdo_pgsql`, `redis` ext.) | Serves the pages; validates input and CSRF tokens; turns a form POST into a queue message; shows status by reading the database (and Redis for not-yet-processed requests). **Never decides a reservation.** | `:80` in container, published as `127.0.0.1:8888` | `redis:6379`, `db:5432` |
| `redis` | `reservation_redis` | `redis:7` with AOF (`appendonly yes`, `appendfsync everysec`) | Durable work queue (`fanfest:requests` stream), dead-letter stream, short-lived "pending" status, processor heartbeat. **Not authoritative** for any reservation. | `:6379` on the backend network only (no host port) | nothing |
| `processor` | `reservation_processor` | `python:3.13-slim` + `psycopg`, `redis` | Reads messages from the stream in the consumer group, validates them, calls the database function, acknowledges the message after the transaction commits, writes a structured log line for every step. Several replicas can run at once. | nothing | `redis:6379`, `db:5432` |
| `db` | `reservation_db` | `postgres:18.7` | Authoritative store: events, attendees, every request and its outcome, held seats. Enforces capacity, duplicate and audit rules with constraints, triggers and row locks (see [02_data_model.md](02_data_model.md)). | `:5432` on the backend network; published as `127.0.0.1:5432` for admin only | nothing |
| *(host)* `Init_DB.py` | — | Python on the host | Creates or resets the `fanfest` schema by running `sql/*.sql` in order. Run by the operator, never by the app. | — | `127.0.0.1:5432` |

### Interfaces

| Interface | Provider | Consumer | Protocol | Address / name | Operations |
|---|---|---|---|---|---|
| Web UI | `web` | Browser | HTTP/1.1 (HTTPS in production behind a proxy) | `http://localhost:8888` | `GET /` (events; my requests when signed in), `GET`/`POST /login.php` (sign in), `POST /logout.php` (sign out), `POST /submit.php` (request a seat), `GET /status.php?key=<request_key>` (one of my requests), `POST /cancel.php` (cancel my seat). Everything except `GET /` and the sign-in page needs a signed-in attendee. |
| Request queue | `redis` | `web` (producer), `processor` (consumer) | RESP over TCP | stream `fanfest:requests`, consumer group `processors` | `XADD`, `XREADGROUP`, `XACK`, `XAUTOCLAIM` |
| Dead-letter queue | `redis` | `processor` | RESP | stream `fanfest:requests:dlq` | `XADD` (processor), read by an operator |
| Pending status | `redis` | `web` (writes, reads), `processor` (deletes) | RESP | hash `fanfest:pending:{request_key}`, set `fanfest:attendee:{attendee_code}:pending` | `HSET`, `HGETALL`, `SADD`, `SREM`, `DEL`, `EXPIRE` |
| Health | `redis` | `processor` (writes), `web` (reads) | RESP | key `fanfest:processor:heartbeat:{consumer}` (TTL 15 s) | `SET … EX 15`, `SCAN`/`EXISTS` |
| Decision API | `db` | `processor` | PostgreSQL wire protocol v3 | `db:5432`, database `${DB_NAME}`, schema `fanfest` | `request_reservation(attendee_code, event_code, channel, requested_at, request_key)`, `cancel_reservation_by_request(request_id, attendee_code, request_key)` |
| Read API | `db` | `web` | PostgreSQL wire protocol v3 | `db:5432` | `SELECT` from `v_event_availability`, `v_web_request` |
| Admin | `db` | operator | PostgreSQL wire protocol v3 | `127.0.0.1:5432` | DDL, seeds, `sql/tests/verify.sql` |

## 1.3 Request flow

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant W as web
    participant R as redis
    participant P as processor
    participant D as db

    B->>W: POST /submit.php (event_id, request_key, csrf; attendee from the signed-in session)
    W->>W: check CSRF, validate fields
    W->>R: XADD fanfest:requests * payload={…request_key…}
    W->>R: HSET fanfest:pending:{request_key} status=pending (EXPIRE 7d)
    W-->>B: 303 → /status.php?key={request_key}
    B->>W: GET /status.php?key=…
    W->>D: SELECT … FROM v_web_request WHERE request_key = …
    D-->>W: (no row yet)
    W->>R: HGETALL fanfest:pending:{request_key}
    W-->>B: "Pending"

    P->>R: XREADGROUP GROUP processors {consumer} STREAMS fanfest:requests >
    R-->>P: entry {stream_id, payload}
    P->>P: validate payload
    P->>D: BEGIN; SELECT * FROM request_reservation(…, request_key); COMMIT
    Note over D: locks the event row, logs the request,<br/>inserts the seat if accepted
    D-->>P: request_id, outcome, outcome_detail
    P->>R: XACK fanfest:requests processors {stream_id}
    P->>R: DEL fanfest:pending:{request_key}

    B->>W: GET /status.php?key=… (page refresh)
    W->>D: SELECT … FROM v_web_request WHERE request_key = …
    D-->>W: status = confirmed | rejected
    W-->>B: "Confirmed" / "Rejected: Event full (16/16)"
```

Cancellation follows the same path. The message type is
`reservation.cancel_requested`, and the pending status is
`cancellation_requested`.

### Failure handling

| Failure | Effect | Recovery |
|---|---|---|
| Redis down when the form is posted | `XADD` fails, so nothing is queued. | `web` shows "service unavailable, nothing was saved" and keeps the same `request_key` in the form, so a retry is the same logical request. |
| Processor crashes after `COMMIT`, before `XACK` | Message stays in the group's pending list. | Another consumer reclaims it with `XAUTOCLAIM` after 30 s idle and calls the function again. `request_key` is `UNIQUE`, so the function returns the original outcome and no second seat is created. |
| Processor crashes before `COMMIT` | Transaction rolls back; message not acked. | Same as above; processed again from scratch. |
| Message fails validation, or fails 5 deliveries | Can't be processed. | Moved to `fanfest:requests:dlq` with the error, acked on the main stream, and the pending hash is set to `status=failed`. No seat is created. |
| Database down | Processor can't commit and doesn't ack. | Messages wait in the stream. The status page shows "pending", and the banner shows "Database unavailable". |
| No processor running | Queue grows; requests stay pending. | The heartbeat key expires, and `web` shows the "Processor unavailable" banner. |

Delivery is **at least once**. Duplicate deliveries are made harmless by the
database (`request_key` unique), not by the queue.

## 1.4 Trust boundaries

| # | Boundary | Between | What crosses it | Controls |
|---|---|---|---|---|
| TB1 | Internet / attendee → app | Browser → `web` | Form fields, cookies, query strings, all **untrusted** | **Sign-in**: email or attendee ID + password, checked inside PostgreSQL by `attendee_sign_in()` against a bcrypt hash that never leaves the database; 5 wrong passwords lock the account for 15 minutes; new session id on sign-in, sign-out after 30 minutes idle. The attendee always comes from the session, never from a form field, and every request page checks the request belongs to that attendee (someone else's looks like "not found"). Session cookie `HttpOnly` + `SameSite=Lax`, strict session mode; CSRF token on every POST, including sign-in and sign-out; after sign-in, only redirects to local paths; server-side validation of every field (UUID v4 format, event must exist); output escaped with `htmlspecialchars`; Post/Redirect/Get; port bound to `127.0.0.1` in development |
| TB2 | Edge → internal queue | `web` → `redis` | Validated request messages | `web` is internet-facing and may be compromised, so its Redis ACL user `web` may only `XADD` to `fanfest:requests`, use `fanfest:pending:*` and `fanfest:attendee:*`, and `SCAN` for heartbeat keys. The `processor` user may only consume, ack and reclaim the request stream, `XADD` to the DLQ, and touch pending, attendee and heartbeat keys. The passwordless `default` user may only `PING` (healthcheck); `admin` is for the operator. ACLs are set on the `redis` service in `docker-compose.yml`; passwords come from `.env`. Redis has no host port. |
| TB3 | Queue → decision maker | `redis` → `processor` | Messages the processor did not create | The processor **re-validates every message** against the contract ([03_message_contract.md](03_message_contract.md)) and never trusts fields such as status or seat number from the payload. The database makes the decision. |
| TB4 | App → authoritative data | `processor`, `web` → `db` | SQL calls | Separate least-privilege database roles (below). The processor can only `EXECUTE` the decision functions, and the web role can only `SELECT` views. Neither can `UPDATE`/`DELETE` tables. Constraints and triggers hold even if a role is misused. |
| TB5 | Operator → database | host → `db` | DDL, resets | The database superuser (`DB_USER` in `.env`, git-ignored) is used only from the host via `127.0.0.1:5432`, never by the apps. Schema objects are owned by the `NOLOGIN` role `fanfest_owner`. `Init_DB.py` asks for confirmation because it drops the schema. |

The compose file uses two networks. `frontend` has `web` only. `backend` has
`web`, `redis`, `processor` and `db`. Only `web:80` and the admin port
`db:5432` are published, and both are bound to loopback.

## 1.5 Which component needs which data store

| Data store | `web` | `processor` | Operator (`Init_DB.py`) | Browser |
|---|---|---|---|---|
| **PostgreSQL `fanfest` schema** (authoritative) | **Read only** via role `fanfest_web`: `SELECT` on `v_event_availability`, `v_web_request`, needed to list events, seats left, and the outcome of a request; and `EXECUTE` on `attendee_sign_in()`, which answers yes/no to a sign-in without revealing password hashes. | **Execute only** via role `fanfest_processor`: `EXECUTE` on `request_reservation`, `cancel_reservation_by_request`. Functions are `SECURITY DEFINER` (owned by `fanfest_owner`, `search_path` pinned), so the role needs no table privileges. | **Superuser** (`DB_USER` from `.env`; objects are owned by the `NOLOGIN` role `fanfest_owner`): create/drop schema, seed data, run verification. | None |
| **Redis** `fanfest:requests` stream | Write (`XADD`) | Read, ack, reclaim (`XREADGROUP`, `XACK`, `XAUTOCLAIM`) | Inspect only (`XINFO`, `XRANGE`) | None |
| **Redis** `fanfest:requests:dlq` | None | Write | Read and replay | None |
| **Redis** `fanfest:pending:*`, `fanfest:attendee:*:pending` | Read and write | Delete or set `failed` | — | None |
| **Redis** `fanfest:processor:heartbeat:*` | Read | Write | — | None |
| **Apache logs** `./logs` volume | Write | — | Read | None |
| **Processor logs** (stdout → `docker logs`) | — | Write | Read | None |

Why the web container can't write to PostgreSQL: it's the only component
exposed to untrusted input. If it is compromised, the attacker can queue
messages, but every one of them still goes through the same validation and
database rules as a normal request. They can't edit seats, counts or the
audit log.

## 1.6 Where each part lives in the repository

| Item | Implemented in |
|---|---|
| `web`, `redis`, `processor`, `db` containers; `frontend`/`backend` networks | `docker-compose.yml`, `Dockerfile` (web), `processor/Dockerfile` |
| Request path: form → `XADD` → processor → `request_reservation()` | `src/includes/data.php` (producer), `processor/processor.py` (consumer) |
| Status page by key, so it works while pending | `src/status.php?key=<request_key>` (`?id=REQ-<n>` still works for seed rows, which have no key) |
| Schema, functions, views | `sql/01_schema.sql`; demo data in `sql/02_*`, `sql/03_*` |
| Database roles `fanfest_owner`, `fanfest_processor`, `fanfest_web` | `sql/04_roles.sql`; passwords from `.env`, set by `Init_DB.py` (and by `sql/05_passwords.sh` on the first `docker compose up`) |
| Attendee sign-in | `src/login.php`, `src/logout.php`, session helpers in `src/includes/bootstrap.php`; `attendee_login` table and `attendee_sign_in()` in `sql/01_schema.sql`. Demo attendees get `DEMO_ATTENDEE_PASSWORD` from `.env`. |
| First-start safety | `sql/00_check_env.sh` stops the first `docker compose up` before anything is created if a `.env` setting can't work; the db healthcheck also requires the `fanfest` schema, so `web` and `processor` don't start against a half-built database |
| Redis ACL users `default`, `web`, `processor`, `admin` | `redis` service command in `docker-compose.yml`; passwords from `.env` |
| Verification of the rules in [02_data_model.md](02_data_model.md) §2.5 | `sql/tests/verify.sql` |
| Required settings | `.env.example` (copy to `.env`) |

Not done yet: HTTPS in front of `web` (production only; until then the session
cookie isn't marked `Secure`), and self-service account features (registration,
password reset). The operator sets passwords with `set_attendee_password()`.
