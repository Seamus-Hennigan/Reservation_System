# 2. Data Model

All authoritative data lives in PostgreSQL, in the schema `fanfest`. The DDL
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
