# 2. Data Model

All data lives in PostgreSQL, in the schema `fanfest`. The DDL
(tables, functions, views) is in `sql/01_schema.sql`, and `sql/04_roles.sql`
sets up roles and privileges. Demo data is in `sql/02_*` and `sql/03_*`.
`sql/tests/verify.sql` proves the rules below hold. All people, events and
emails are fictional.

## 2.1 Entities and relationships

```mermaid
erDiagram
    campus_location ||--o{ event : "hosts"
    event ||--o{ reservation_request : "is requested in"
    attendee ||--o{ reservation_request : "makes"
    reservation_request ||--o| reservation : "if ACCEPTED, creates"
    event ||--o{ reservation : "holds seats"
    attendee ||--o{ reservation : "holds"
    reservation_request ||--o| reservation_cancellation : "cancelled by"
    attendee ||--o| attendee_login : "signs in with"

    campus_location {
        smallint location_id PK
        text location_name UK
    }
    event {
        int event_id PK
        text event_code UK
        text event_name
        smallint location_id FK
        int capacity
        int reserved_count "derived by trigger"
        timestamptz starts_at
        bool registration_open
        dataset_kind dataset_kind
        bool is_fictional
    }
    attendee {
        int attendee_id PK
        text attendee_code UK
        text first_name
        text last_name
        text email UK "case-insensitive"
        bool is_active
        bool is_test_fixture
    }
    attendee_login {
        int attendee_id PK,FK
        text password_hash "bcrypt"
        int failed_attempts
        timestamptz locked_until
        timestamptz last_sign_in_at
    }
    reservation_request {
        bigint request_id PK
        uuid request_key UK "idempotency / correlation"
        int event_id FK
        int attendee_id FK
        timestamptz requested_at
        text channel
        request_outcome outcome
        text outcome_detail
    }
    reservation {
        bigint reservation_id PK
        int event_id FK
        int attendee_id FK
        bigint request_id FK,UK
        request_outcome request_outcome "always ACCEPTED"
        timestamptz reserved_at
    }
    reservation_cancellation {
        bigint cancellation_id PK
        bigint request_id FK,UK
        uuid request_key UK
        timestamptz cancelled_at
    }
```

| Entity | Meaning | Relationships |
|---|---|---|
| `campus_location` | A place where events happen (North Campus, South Campus). | 1 location → many events |
| `event` | Something attendees can reserve a seat at, with a fixed capacity. | many events → 1 location; 1 event → many requests, many reservations |
| `attendee` | A person who can request seats. Identified to users by `attendee_code` (`FAN-0001`). | 1 attendee → many requests, many reservations |
| `attendee_login` | Sign-in credentials: a bcrypt password hash, plus the failed-attempt count and lock time. Hashes never leave the database. | 1 attendee → 0 or 1 login (test fixtures have none) |
| `reservation_request` | **Append-only audit log.** One row for *every* request ever decided, whatever the outcome. | many → 1 event, many → 1 attendee; 1 request → 0 or 1 reservation |
| `reservation` | **One held seat.** Exists only while the seat is held; deleting it frees the seat. | 1 reservation → exactly 1 accepted request, 1 event, 1 attendee |
| `reservation_cancellation` | **Append-only log** of seats given back. Records that an accepted request's seat was released, so cancellations are also logged and idempotent. | 1 accepted request → 0 or 1 cancellation |

Enumerated types:

- `request_outcome`: `ACCEPTED`, `REJECTED_CAPACITY`, `REJECTED_DUPLICATE`,
  `REJECTED_REGISTRATION_CLOSED`, `REJECTED_ATTENDEE_INACTIVE`
- `dataset_kind`: `REQUIRED_DEMO`, `ADDITIONAL_DEMO`, `TEST_FIXTURE`

## 2.2 Keys

| Table | Primary key | Natural / alternate keys | Foreign keys |
|---|---|---|---|
| `campus_location` | `location_id` (identity) | `location_name` unique | — |
| `event` | `event_id` (identity) | `event_code` unique; (`event_name`, `location_id`, `starts_at`) unique | `location_id` → `campus_location` (`ON DELETE RESTRICT`) |
| `attendee` | `attendee_id` (identity) | `attendee_code` unique; `lower(email)` unique | — |
| `attendee_login` | `attendee_id` | — | `attendee_id` → `attendee` (`RESTRICT`) |
| `reservation_request` | `request_id` (identity) | `request_key` unique (NULL allowed for seeded rows); (`request_id`, `event_id`, `attendee_id`, `outcome`) unique, the target of the composite FK below | `event_id` → `event`, `attendee_id` → `attendee` (both `RESTRICT`) |
| `reservation` | `reservation_id` (identity) | `request_id` unique; (`event_id`, `attendee_id`) unique | `event_id` → `event`; `attendee_id` → `attendee`; **composite** (`request_id`, `event_id`, `attendee_id`, `request_outcome`) → `reservation_request` (`request_id`, `event_id`, `attendee_id`, `outcome`) |
| `reservation_cancellation` | `cancellation_id` (identity) | `request_id` unique; `request_key` unique (the cancel message's own key) | `request_id` → `reservation_request` (`RESTRICT`) |

Surrogate identity keys are used for joins. The `*_code` columns are the
stable IDs that users, messages and logs use, so internal ids never have to
leave the database.

## 2.3 Constraints

| Constraint | Where | Rule it enforces |
|---|---|---|
| `event_reserved_within_capacity` | `CHECK (reserved_count BETWEEN 0 AND capacity)` | An event can never be overbooked, even by direct SQL. Also blocks shrinking `capacity` below the seats already held. |
| `capacity > 0` | `event` | Events have real capacity. |
| `event_code ~ '^[A-Z0-9-]{3,20}$'` | `event` | Codes are safe for URLs, messages and logs. |
| `attendee_code ~ '^(FAN\|TST)-[0-9]{4}$'` | `attendee` | One well-defined attendee id format. |
| `email ~* '^[a-z0-9._-]+@fanfest\.example$'` + unique `lower(email)` | `attendee` | Only fictional reserved-domain emails; no case-variant duplicates. |
| `event_must_be_fictional`, `event_test_fixture_labeled`, `attendee_fixture_labeled` | `event`, `attendee` | Test rows are always labelled `[TEST FIXTURE]` / `TST-`, and all data is fictional. |
| `channel IN ('web','mobile','kiosk','load_test')` | `reservation_request` | Known request sources only. |
| `reservation_one_per_attendee_event` | `UNIQUE (event_id, attendee_id)` | At most one held seat per attendee per event. |
| `reservation_from_accepted_request` | composite FK + `CHECK (request_outcome = 'ACCEPTED')` | A seat can exist only if an **accepted** request for the **same** event and attendee exists. |
| `reservation_request_key_uq` | `UNIQUE (request_key)` | The same logical request is never decided twice. |
| `UNIQUE (request_id)`, `UNIQUE (request_key)` | `reservation_cancellation` | A seat is released at most once, and the same cancel message is never applied twice. |
| `ON DELETE RESTRICT` on all FKs | everywhere | History can't be lost by deleting an event or attendee. |

| Trigger | Fires | Effect |
|---|---|---|
| `reservation_count_aiud` | `AFTER INSERT OR DELETE ON reservation` | Adds or subtracts 1 from `event.reserved_count`. The `CHECK` then rejects the insert if it would go over capacity. |
| `event_protect_count_bu` | `BEFORE UPDATE OF reserved_count ON event` | Only the reservation trigger may change the count; manual edits raise an error. |
| `reservation_no_move_bu` | `BEFORE UPDATE OF event_id, attendee_id ON reservation` | Seats can't be moved; cancel and request again instead. |
| `reservation_request_immutable_bu` | `BEFORE UPDATE ON reservation_request` | The request log can't be rewritten. |
| `reservation_cancellation_immutable_bu` | `BEFORE UPDATE ON reservation_cancellation` | The cancellation log can't be rewritten. |

## 2.4 Ownership of authoritative data

| Data | Authoritative store | Only writer | Others |
|---|---|---|---|
| Locations, events, capacity, registration open/closed | PostgreSQL `event`, `campus_location` | Operator (`fanfest_owner`) | `web` reads via `v_event_availability` |
| Attendees, active flag | PostgreSQL `attendee` | Operator | Read by functions |
| Sign-in passwords, failed attempts, locks | PostgreSQL `attendee_login` | Operator sets passwords (`set_attendee_password()`); `attendee_sign_in()` updates attempts and locks | `web` can only ask `attendee_sign_in()` for a yes/no; the web session only holds the attendee code and name |
| Whether a request was accepted or rejected, and why | PostgreSQL `reservation_request` | `request_reservation()` (run by processor) | `web` reads via `v_web_request` |
| Who holds a seat right now | PostgreSQL `reservation` | `request_reservation()` / `cancel_reservation_by_request()` (run by processor) | — |
| Which seats were given back, and by which cancel message | PostgreSQL `reservation_cancellation` | `cancel_reservation_by_request()` | `v_web_request` shows the request as `cancelled` |
| Seats taken per event | PostgreSQL `event.reserved_count` | Trigger on `reservation` only | Derived; always equals `count(reservation)` (checked by `verify.sql`) |
| "Request received, not yet decided" | Redis `fanfest:pending:{request_key}` | `web` creates; processor removes | **Not authoritative.** Shows only that a message is queued. It is never a reservation, and the database wins whenever both have a row. |
| Work in flight | Redis `fanfest:requests` stream | `web` adds; processor acks | Losing it loses undecided requests but never corrupts seats. AOF persistence limits the loss to about 1 s. |

Only the database functions decide outcomes. The web app and the processor
never compute "is there a seat left?" themselves.

## 2.5 How the design enforces the reservation rules

| Rule | How it is enforced | Proven by (`sql/tests/verify.sql`) |
|---|---|---|
| **No overbooking**, even with many simultaneous requests | `request_reservation()` takes `SELECT … FOR UPDATE` on the event row, so requests for one event are decided one at a time across all processor replicas. Then the capacity `CHECK` on `reserved_count` is a last line of defense that also blocks direct inserts. | Test (a): direct insert into a full event → `check_violation`. Section 1: WWE event fills at 16/16, and requests 17–18 are `REJECTED_CAPACITY`. |
| **One seat per attendee per event** | Function returns `REJECTED_DUPLICATE` if a seat exists; `UNIQUE (event_id, attendee_id)` blocks it at the table level. | Test (b) → `unique_violation`. Section 1: 4 duplicate requests rejected in the seed data. |
| **Every request is recorded with its outcome** | The function always inserts a `reservation_request` row before (optionally) inserting the seat, in the same transaction. The log can't be updated. | Sections 2 and 7: every accepted request holds its seat or has a cancellation; test (f): updating the log fails. |
| **A seat only comes from an accepted request** | Composite FK to (`request_id`, `event_id`, `attendee_id`, `outcome='ACCEPTED'`). | Test (c): seat from a rejected request → `foreign_key_violation`. |
| **Closed events and inactive attendees are refused** | Function checks `registration_open` and `is_active` → `REJECTED_REGISTRATION_CLOSED` / `REJECTED_ATTENDEE_INACTIVE`. | Section 1: Trivia (closed) and FAN-0024 (inactive) requests rejected. |
| **Seat counts are always correct** | `reserved_count` changes only through the trigger; manual edits are blocked. | Test (d); sections 2 and 7: count equals rows. |
| **Cancelling frees the seat** | `cancel_reservation_by_request()` deletes the `reservation` row, which decrements the count via trigger, and logs a `reservation_cancellation` row; the request row stays as history. | Test (e): cancel FAN-0016, then FAN-0017 is accepted. |
| **Retries and duplicate messages don't double-book** | `request_key` (from the form, carried in the message) is `UNIQUE`; the function returns the existing request when it sees a known key. | Section 5: same key twice → same `request_id`. |
| **A cancel can't remove a newer booking** | Cancel by `request_id` (the accepted request being cancelled), not by attendee + event, so a delayed cancel message can't free a seat that was re-booked later. Logged in `reservation_cancellation` with its own `request_key`, so a redelivered cancel gets the same answer. Cancelling someone else's request or a rejected one is refused. | Section 4: a late cancel of an old request → `ALREADY_CANCELLED`, newer booking kept. |
| **Passwords stay safe, and guessing is limited** | Passwords are stored as bcrypt hashes (pgcrypto, cost 10) and checked inside `attendee_sign_in()`, so `web` never sees a hash. 5 wrong passwords in a row lock the account for 15 minutes. An unknown login takes as long as a real check. Passwords under 8 characters are refused. | Section 8 |
| **Each app can only do its own job** | `web` can only `SELECT` two views and call `attendee_sign_in()`; `processor` can only `EXECUTE` the two decision functions (`SECURITY DEFINER`, owned by `fanfest_owner`). See §2.7. | Section 6: each role is refused everything else. |

Rejection precedence in `request_reservation()` is:
duplicate → registration closed → attendee inactive → capacity.
The reason shown is the first rule that fails.

## 2.5a Course rules: where each is enforced

The course sets eight rules, quoted here word for word. For each one, the
table gives the component that enforces it, why there, and what proves it. A
check in the web page never counts on its own: every rule also rests on the
processor or the database, and the web only displays what the database
decided. Rows that §2.5 or the architecture's
[failure handling](01_architecture.md#failure-handling) already explain are
kept short and link there. Test and section numbers refer to
`sql/tests/verify.sql`.

| Rule | Where it is enforced (component, plus file/function/constraint) | Why there | How it is proven |
|---|---|---|---|
| 1. Never more confirmed reservations than capacity. | **db**: `request_reservation()` locks the event row (`SELECT … FOR UPDATE`) and returns `REJECTED_CAPACITY` once `reserved_count >= capacity`. The `event_reserved_within_capacity` CHECK, kept up to date by the `reservation_count_aiud` trigger, is the backstop. Details in [§2.5](#25-how-the-design-enforces-the-reservation-rules) (No overbooking). | Only the database sees every request from every processor replica, and every direct SQL write. A check anywhere else could be raced or skipped. | Test (a): direct insert into a full event → `check_violation`. Section 1: WWE fills at 16/16 and 2 more requests are `REJECTED_CAPACITY`. `check_invariants` (sections 2 and 7) finds no event over capacity. All of this runs in one session; there is no concurrent load test yet. |
| 2. One confirmed reservation per attendee per event. | **db**: `reservation_one_per_attendee_event`, a `UNIQUE (event_id, attendee_id)` on `reservation`. `request_reservation()` checks it first and returns `REJECTED_DUPLICATE`. The constraint covers held seats only, so after a cancel the attendee can book again. See [§2.5](#25-how-the-design-enforces-the-reservation-rules) (One seat per attendee per event). | A table constraint holds for every writer, including direct SQL. The web only sees a snapshot, so two browser tabs could both pass a check in the page. | Test (b) → `unique_violation`. Section 1: 4 duplicate seed requests rejected. Section 4: FAN-0002 cancels a Heat seat and then books it again. |
| 3. Repeating the same logical request creates no new reservation and uses no extra seat. | **web**: every form gets a `request_key` from `new_request_key()` (`bootstrap.php`). If queueing fails, `submit.php` sends the form back with the same key, and `already_submitted()` (`data.php`) skips a second `XADD` for a key that is already pending or decided.<br>**db**: `reservation_request_key_uq` (`UNIQUE (request_key)`). `request_reservation()` checks the key after taking the event lock and returns the existing row. Cancels have their own `UNIQUE (request_key)` on `reservation_cancellation`. See [§2.5](#25-how-the-design-enforces-the-reservation-rules) (Retries and duplicate messages).<br>**processor**: a redelivered message is simply decided again and gets the original outcome ([failure handling](01_architecture.md#failure-handling)). | The key is made where the logical request starts, in the form, so a retry and a queue redelivery carry the same key. The web's check is only a shortcut: two posts can race it, and the queue delivers at least once. Under the event lock, the database is the only place two copies can't both get through. | Section 5: same key twice → same `request_id` and one log row; inserting a used key directly → `unique_violation`. Section 4: a redelivered cancel gets the same answer and logs only one cancellation. |
| 4. Reservation and capacity stay consistent if processing fails. | **db**: `request_reservation()` writes the request row and the seat in one transaction, and `reserved_count` changes only through the `reservation_count_aiud` trigger inside that same transaction (`event_protect_count_bu` blocks manual edits).<br>**processor**: `decide_request()` and `decide_cancel()` run inside `conn.transaction()`. `handle()` calls `finish_ok()` (`XACK`) only after the commit. On a connection error or timeout it does not ack, so `XAUTOCLAIM` hands the message out again after 30 s; after 5 failed deliveries it goes to the DLQ. See [failure handling](01_architecture.md#failure-handling). | The seat, the log row and the count must change together or not at all, and only a database transaction can promise that. Acking after the commit means a crash at any point either re-runs the message (safe because of rule 3) or finds it already decided. | `check_invariants` (sections 2 and 7): counts match seat rows, every accepted request holds its seat or has a cancellation, and no cancelled request still holds a seat. Test (d): editing the count by hand fails. There is no processor-crash test yet. |
| 5. Invalid requests get useful errors and change no valid data. | **web**: `submit.php` checks the CSRF token, that the event exists (`get_event()`) and the key format (`is_request_key()`), and answers with a specific message such as "Choose an event from the list." before anything is queued. `cancel.php` and `submit_cancellation()` accept only the attendee's own confirmed seat.<br>**processor**: `validate()` re-checks every field against the [message contract](03_message_contract.md) (TB3). `dead_letter()` moves a bad message to `fanfest:requests:dlq` with an error code (`invalid_payload`, `unsupported_version` or `unknown_type`) and marks its pending hash, if there is one, `failed`. An unknown attendee, event or request (`P0002`) becomes `unknown_reference`; an integrity error becomes `integrity_error`.<br>**db**: the functions raise `no_data_found` for unknown codes, which rolls the transaction back. CHECK, UNIQUE and FK constraints and the immutability triggers refuse bad writes, and the web role can't write at all ([§2.7](#27-roles-and-privileges)). A valid request that is refused (full, duplicate, closed, inactive) is not an error: it is logged as `REJECTED_*` with a reason the page shows ([03 §3.5](03_message_contract.md#35-status-values)). | The web is the only place that can answer the user at once, but it faces untrusted input and, if compromised, could queue anything. So the processor re-checks before the database, and the database refuses anything that would break a rule. A dead-lettered request shows as `failed` with a reason from `failure_reason()`, so the user learns that nothing was saved. | Section 4: unknown request id → `no_data_found`. Sections 3 and 5: bad direct writes are refused. Section 6: each app role is refused everything outside its job. Section 7: the invariants still hold afterwards. The web error messages and the processor's `validate()` and DLQ path have no automated test yet. |
| 6. The client shows pending, confirmed and rejected as different states. | **db**: `v_web_request` works out `status`: `rejected` when the outcome isn't `ACCEPTED` (with `reason`), `cancelled` when it was accepted but the seat row is gone, otherwise `confirmed`.<br>**web**: `get_request_by_key()` (`data.php`), used by `status.php`, reads `v_web_request` first. Only if that has no row does it read the Redis pending mark `fanfest:pending:{key}` (`redis_pending()`). `pending_row()` shows that mark as `pending`, or as `failed` if the processor's `dead_letter()` set `status=failed` on it when it moved the message to the dead-letter queue. `get_requests_for()` does the same for the ticket wallet and drops Redis entries whose key the database has already decided. A confirmed seat with a cancel still queued shows as `cancellation_requested` (`apply_cancel_overlay()`). `status_info()` (`bootstrap.php`) gives each status its own label, CSS class and meaning (Pending: "Saved but not processed yet. This is not a reservation."), and `stamp()` (`layout.php`) draws it. `status.php` reloads every 5 s while a request is pending and shows the Cancel button only when it is confirmed.<br>**processor**: `finish_ok()` deletes the pending mark only after the commit. | Confirmed and rejected come only from the database, so **the database result wins**: once `v_web_request` has a row for the key, the pending mark is ignored. Redis only fills the gap before the processor decides and is not authoritative ([§2.4](#24-ownership-of-authoritative-data)). Because the pending mark is deleted only after the commit, there is no moment when neither store has the request. One mapping function serves every page, so the wallet and the status page can't disagree. | README [Try it in the browser](../README.md#try-it-in-the-browser), steps 1–3, walks through Pending → Confirmed, Rejected and Cancelled by hand. Test (e) checks that `v_web_request` shows `cancelled` after a cancel. The PHP status logic has no automated test yet. |
| 7. A down component never makes an unconfirmed reservation look successful. | **web**: `confirmed` can only come from a `v_web_request` row. `pending_row()` can only give `pending` or `failed`, and `status_info()` shows any unknown status as "Status unknown. Treat this as not reserved." If Redis is down when the form is posted, `enqueue()` throws and `produce()` returns "The reservation service is unavailable. Nothing was saved."; the form keeps its key. If the database is down, `db_read()` returns its fallback, so a request shows as pending or not found, never confirmed. `get_system_status()` checks the database (`SELECT 1`), Redis (`PING`) and processor heartbeats (`fanfest:processor:heartbeat:*`, 15 s TTL), and `render_header()` (`layout.php`) shows "… offline. New requests stay Pending. Nothing is confirmed until it's back."<br>**processor**: never acks before the commit, so while the database is down messages wait in the stream and stay pending.<br>**db**: the only writer of seats ([§2.4](#24-ownership-of-authoritative-data)). | Success is shown only from the authoritative store, so when a component on the path is down the page falls back to a safe answer: pending, failed or not found. The page is where the user sees status, so the fallback has to be chosen there, but it is only safe because the processor never acks before the commit and Redis never holds a confirmation. | The expected result of each outage is listed in [failure handling](01_architecture.md#failure-handling). There is no automated outage test yet. |
| 8. Confirmed records survive the documented app and database restart tests. | **db**: a confirmed seat is a committed `reservation` row in PostgreSQL's data directory, which `docker-compose.yml` keeps on the host in `db_data/` (mounted at `/var/lib/postgresql`), so it outlives the container.<br>**redis**: `redis_data/` (mounted at `/data`) with AOF (`appendonly yes`, `appendfsync everysec`) keeps queued, undecided requests through a Redis restart; up to about 1 s of them can be lost ([§2.4](#24-ownership-of-authoritative-data)). Redis holds no confirmed records.<br>**processor**: `handle()` commits the decision before `finish_ok()` sends `XACK`, so a restart between the two only redelivers the message, and `request_reservation()` returns the same outcome for the same `request_key`.<br>**web** and **processor** hold no reservation state, and every service has `restart: unless-stopped`. | Durability belongs in the authoritative store. The app containers keep nothing, so they can be restarted or rebuilt without losing a reservation. | Restart test planned for Milestone 3. [README §4](../README.md#4-stop) states the expected result (`docker compose down`, then `docker compose up -d`), but there is no test for it yet. |

## 2.6 Views

| View | Used by | Purpose |
|---|---|---|
| `v_event_availability` | `web`, reports | Capacity, seats left, and `OPEN` / `FULL` / `CLOSED` per event |
| `v_web_request` | `web` | One row per request: `status` is `confirmed` (seat held), `cancelled` (accepted, seat since released) or `rejected` (with `reason`) |
| `v_request_outcomes` | reports | Count of each outcome per event |
| `v_request_log` | reports, debugging | Full request log with names and codes |

## 2.7 Roles and privileges

Set up by `sql/04_roles.sql`. Passwords are not in git: `Init_DB.py` sets them
from `.env`, and so does `sql/05_passwords.sh` on the first
`docker compose up`.

| Role | Login | Privileges | Used by |
|---|---|---|---|
| `fanfest_owner` | No | Owns the schema and every table, view, function and type in it | Nobody logs in as it; the `SECURITY DEFINER` functions run as it |
| `fanfest_processor` | Yes | `USAGE` on the schema; `EXECUTE` on `request_reservation()` and `cancel_reservation_by_request()` only | `processor` |
| `fanfest_web` | Yes | `USAGE` on the schema; `SELECT` on `v_event_availability` and `v_web_request`; `EXECUTE` on `attendee_sign_in()` | `web` |
| `DB_USER` from `.env` | Yes | Superuser (created by the postgres image) | Operator and `Init_DB.py` only |

Default `PUBLIC` privileges on the schema, tables and functions are revoked,
including PostgreSQL's default `EXECUTE` on new functions. The operator-only
functions `cancel_reservation(attendee_code, event_code)` and
`set_attendee_password(attendee_code, password)` are not granted to either app
role.
