# 4. Decision Log

This log records the main design decisions for the Campus Fan Fest reservation
system: what was decided, why, what else was considered, and what it means for
the rest of the system. Newest decisions go at the bottom. A decision is never
deleted. If one is replaced, its status says so and points to the new one.

Statuses: **Accepted** (in the code now), **Superseded** (replaced by a later
decision), **Deferred** (agreed not to do yet).

| ID | Date | Decision | Status |
|---|---|---|---|
| [D-01](#d-01-load-the-database-from-the-sql-files-with-init_dbpy-for-resets) | 2026-11-21, changed 2026-12-05 | Load the database from the `sql/` files, with `Init_DB.py` for resets | Accepted |
| [D-02](#d-02-store-a-request-key-so-a-retry-never-books-twice) | 2026-12-05 | Store a request key so a retry never books twice | Accepted |
| [D-03](#d-03-derive-website-statuses-from-a-view-over-the-request-log) | 2026-12-05 | Derive website statuses from a view over the request log | Accepted |
| [D-04](#d-04-the-website-queues-requests-only-the-processor-decides) | 2026-12-10 | The website queues requests; only the processor decides | Accepted (supersedes the 2026-12-05 interim) |
| [D-05](#d-05-find-a-request-by-its-key-and-show-failed-requests) | 2026-12-10 | Find a request by its key, and show failed requests | Accepted |
| [D-06](#d-06-cancel-by-request-and-record-every-cancellation) | 2026-12-10 | Cancel by request, and record every cancellation | Accepted |
| [D-07](#d-07-one-database-role-per-app-with-only-the-rights-it-needs) | 2026-12-10 | One database role per app, with only the rights it needs | Accepted |
| [D-08](#d-08-one-redis-user-per-app-and-no-redis-port-on-the-host) | 2026-12-10 | One Redis user per app, and no Redis port on the host | Accepted |
| [D-09](#d-09-secrets-live-in-env-and-never-in-git) | 2026-12-10 | Secrets live in `.env` and never in git | Accepted |
| [D-10](#d-10-prove-the-data-rules-with-a-rolled-back-sql-test-script) | 2026-12-10 | Prove the data rules with a rolled-back SQL test script | Accepted |
| [D-11](#d-11-check-passwords-inside-the-database) | 2026-12-10 | Check passwords inside the database | Accepted |
| [D-12](#d-12-the-sign-in-session-decides-who-the-attendee-is) | 2026-12-10 | The sign-in session decides who the attendee is | Accepted |
| [D-13](#d-13-one-demo-password-and-no-self-registration-yet) | 2026-12-10 | One demo password, and no self-registration yet | Accepted |
| [D-14](#d-14-stop-a-broken-first-start-instead-of-running-half-built) | 2026-12-10 | Stop a broken first start instead of running half-built | Accepted |
| [D-15](#d-15-database-admin-port-on-localhost-only-and-configurable) | 2026-12-10 | Database admin port on localhost only, and configurable | Accepted |
| [D-16](#d-16-files-readable-by-the-containers-processor-runs-as-non-root) | 2026-12-10 | Files readable by the containers; processor runs as non-root | Accepted |
| [D-17](#d-17-not-yet-https-and-self-service-accounts) | 2026-12-10 | Not yet: HTTPS and self-service accounts | Deferred |

---

### D-01 Load the database from the `sql/` files, with `Init_DB.py` for resets

**Date:** 2026-11-21, changed 2026-12-05 · **Status:** Accepted

**Context.** The PostgreSQL image runs the files in `/docker-entrypoint-initdb.d`
only when it creates a new, empty database. During development the database
needs resetting many times.

**Decision.** The schema and demo data live in numbered files in `sql/`
(`00_` to `05_`). Compose mounts `sql/` into `/docker-entrypoint-initdb.d`, so
the first `docker compose up` loads them. `Init_DB.py` runs the same `.sql`
files in one transaction against a running database, then sets the role and
demo passwords from `.env`. It asks before it runs, because `01_schema.sql`
starts with `DROP SCHEMA fanfest CASCADE` (`--yes` skips the question).

**History.** The first `Init_DB.py` (2026-11-21) held `CREATE TABLE`
statements in a Python dict, to be filled in later. When the schema files
arrived (2026-12-05), it was changed to run them instead, so the schema is
written in one place only.

**Alternatives.**
- Python-only setup. Rejected: it duplicates the schema.
- First-start loading only. Rejected: every reset would mean deleting
  `db_data/`, which Docker creates owned by root.

**Consequences.** The `.sh` files in `sql/` only run on the first start, so
`Init_DB.py` sets the passwords itself. A reset deletes all requests and seats.

**Where.** `sql/`, `Init_DB.py`, `docker-compose.yml` (`db` volumes).

---

### D-02 Store a request key so a retry never books twice

**Date:** 2026-12-05 · **Status:** Accepted

**Context.** The request form sends a random key (UUID) so that a double click
or a resubmitted form doesn't book twice, but the schema had nowhere to store
it. With only the "one seat per attendee per event" rule, a retry of a
confirmed request would come back as "Rejected (duplicate)" instead of showing
the original ticket. The queue (D-04) also delivers each message *at least*
once, so the processor can see the same message twice.

**Decision.** `reservation_request.request_key` is a `uuid` with a `UNIQUE`
constraint. `request_reservation()` takes the key as its last, optional
parameter. If the key was already used, it returns the original row instead
of deciding again. It checks after locking the event row, so two copies that
arrive at the same moment can't both be decided.

**Alternatives.**
- Rely on the duplicate rule. Rejected: a retry looks like a rejection.
- Remember keys only in Redis. Rejected: the database is the source of truth,
  and Redis data can be lost.

**Consequences.** Seed rows have no key, which is why the parameter is
optional and the seed files didn't need to change.

**Where.** `sql/01_schema.sql`. Proven by `sql/tests/verify.sql` section 5.

---

### D-03 Derive website statuses from a view over the request log

**Date:** 2026-12-05 · **Status:** Accepted

**Context.** `reservation_request` is an audit log, and a trigger blocks any
update to it. The website still needs one status per request: confirmed,
rejected or cancelled.

**Decision.** The view `v_web_request` works out the status when it is read:
a rejected outcome gives **rejected** (with the reason), an accepted request
whose seat still exists gives **confirmed**, and an accepted request whose
seat is gone gives **cancelled**.

**Alternatives.**
- A status column that is updated on cancel. Rejected: it would break the
  "history never changes" rule.

**Consequences.** History is never edited. The web role reads this view
instead of the tables (D-07).

**Where.** `sql/01_schema.sql` (`v_web_request`).

---

### D-04 The website queues requests; only the processor decides

**Date:** 2026-12-10 · **Status:** Accepted. It supersedes the interim
version of 2026-12-05.

**Context.** The architecture ([01_architecture.md](01_architecture.md))
sends every request from `web` through a Redis queue to `processor`, which
asks the database to decide it. On 2026-12-05 Redis and the processor didn't
exist yet, so as an interim step the website called `request_reservation()`
itself. The compose file and processor were added on 2026-12-10.

**Decision.** The website only checks the form, adds a message to the Redis
stream `fanfest:requests` in the format from
[03_message_contract.md](03_message_contract.md), and marks it pending in
Redis. The processor reads the stream as consumer group `processors`, asks
the database to decide, and acknowledges the message. Messages it can't
process go to `fanfest:requests:dlq`. When showing a status, the website uses
the database result if there is one, and the Redis pending mark otherwise.

**Alternatives.**
- Keep the website calling the database directly (the interim). Rejected: it
  skips the queue the architecture requires, and the website would need the
  right to change data.

**Consequences.** A new request shows **Pending** for a moment. The website
no longer needs to change any data, which makes D-07 possible. A heartbeat key
lets the website show a "Processor offline" banner.

**Where.** `src/includes/data.php` (producer), `processor/processor.py`
(consumer), `src/redis.php`.

---

### D-05 Find a request by its key, and show failed requests

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** Because of D-04, a pending request has no database row and no
request number yet, only its key. Some messages can never be processed (for
example an unknown attendee), and the processor moves them to the
dead-letter queue.

**Decision.** The status page is `status.php?key=<request_key>`. The old
`?id=REQ-<n>` links still work for seed rows, which have no key. A new
**Failed** status tells the attendee that nothing was reserved and they can
send the request again.

**Where.** `src/status.php`, `src/includes/bootstrap.php` (`status_info()`),
`src/assets/css/style.css`.

---

### D-06 Cancel by request, and record every cancellation

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** The processor as supplied read a request's status, then cancelled
"the seat this attendee has for this event". If two cancel messages for the
same seat arrived and the attendee booked that event again in between, the
second cancel would release the *new* seat.

**Decision.** `cancel_reservation_by_request(request_id, attendee_code,
request_key)` locks the event row, removes only the seat that belongs to that
request, and writes a row to the new `reservation_cancellation` table (one per
request; a trigger blocks edits). Every cancel gets a definite answer:
`CANCELLED`, `ALREADY_CANCELLED`, `REJECTED_NOT_OWNER` or
`REJECTED_NOT_ACCEPTED`. A resent cancel message gets the same answer.

**Alternatives.**
- Keep cancelling by attendee and event. Rejected because of the race above.
  The old `cancel_reservation(attendee_code, event_code)` stays for the
  operator only.

**Where.** `sql/01_schema.sql`, `processor/processor.py` (`decide_cancel`).
Proven by `sql/tests/verify.sql` section 4.

---

### D-07 One database role per app, with only the rights it needs

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** Until then, the website and processor both connected as the
database superuser from `.env`. The website is the only part that faces the
internet (trust boundary TB1 in [01_architecture.md](01_architecture.md)).

**Decision.**
- `fanfest_owner` owns every object and cannot log in.
- The decision functions and `attendee_sign_in()` are `SECURITY DEFINER`, so
  they run with the owner's rights. Their `search_path` is pinned to
  `fanfest, pg_temp`, so a caller can't substitute their own tables.
- `fanfest_web` can read `v_event_availability` and `v_web_request`, and can
  call `attendee_sign_in()`.
- `fanfest_processor` can call `request_reservation()` and
  `cancel_reservation_by_request()`, and nothing else.
- All default `PUBLIC` rights are revoked.

**Alternatives.**
- Keep one shared superuser. Rejected: a bug in the website could then change
  or delete any data.

**Consequences.** A compromised website can't edit seats, counts or the audit
log. The events list reads `v_event_availability`, which gained `event_id`.
The operator still uses the superuser.

**Where.** `sql/04_roles.sql`, `docker-compose.yml`. Documented in
[02_data_model.md](02_data_model.md) §2.7. Proven by `sql/tests/verify.sql`
section 6.

---

### D-08 One Redis user per app, and no Redis port on the host

**Date:** 2026-12-10 · **Status:** Accepted

**Decision.** Redis ACL users are set on the `redis-server` command line in
compose:
- `default` has no password and can only `PING` (for the healthcheck).
- `web` can add to the request stream and manage the pending keys.
- `processor` can read, acknowledge and claim stream messages, write to the
  dead-letter queue, and set its heartbeat.
- `admin` can do everything, for the operator.

Redis has no port on the host, so only containers on the `backend` network
can reach it.

**Alternatives.**
- One password for everything. Rejected: a compromised website could then
  read or delete the whole queue.

**Where.** `docker-compose.yml` (`redis` service), `src/redis.php`,
`processor/processor.py`.

---

### D-09 Secrets live in `.env` and never in git

**Date:** 2026-12-10 · **Status:** Accepted

**Decision.** Every password comes from `.env`, which git ignores. The
committed `.env.example` lists each variable. Compose uses `${VAR:?message}`,
so it refuses to start if a required password is missing. Values may only use
letters, digits, `-` and `_`, because they are passed on the Redis command
line.

**Consequences.** Each person makes their own `.env` (README step 1).

**Where.** `.env.example`, `.gitignore`, `docker-compose.yml`.

---

### D-10 Prove the data rules with a rolled-back SQL test script

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** [02_data_model.md](02_data_model.md) §2.5 cited
`sql/tests/verify.sql` as proof for each rule, but the file didn't exist.

**Decision.** `verify.sql` runs inside `BEGIN … ROLLBACK`, so it never changes
data. Each check raises `FAIL …` and stops the run if a rule is broken. It
covers the seed outcomes, the seat-count invariants, tests (a) to (g),
cancellation, retries, role rights and sign-in. The README runs it from inside
the `db` container, so the command is the same on any computer.

**Consequences.** Section 1 checks the untouched demo data, so run it right
after a start or reset.

**Where.** `sql/tests/verify.sql`, `README.md` (Test).

---

### D-11 Check passwords inside the database

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** Attendees need to sign in, but under D-07 the website must not
read raw tables.

**Decision.**
- The `attendee_login` table stores a bcrypt hash (pgcrypto, cost 10), the
  number of failed attempts, and a lock time.
- `attendee_sign_in(login, password)` checks the password inside the database
  and returns only `OK`, `INVALID`, `LOCKED` or `INACTIVE`, plus the
  attendee's code and name.
- Attendees sign in with their email (any case) or attendee ID.
- 5 wrong passwords in a row lock the account for 15 minutes.
- An unknown login still runs a bcrypt check, so response time doesn't reveal
  which accounts exist.

**Alternatives.**
- PHP `password_hash()` / `password_verify()` in the website. Rejected: the
  website would have to read password hashes, which breaks D-07.

**Consequences.** The website never sees a password hash. Passwords are set
with `set_attendee_password()`, which only the operator can call. Test-fixture
attendees have no login.

**Where.** `sql/01_schema.sql`, `sql/04_roles.sql`, `src/includes/data.php`
(`check_sign_in()`). Proven by `sql/tests/verify.sql` section 8.

---

### D-12 The sign-in session decides who the attendee is

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** Before sign-in, the request form had an attendee ID field.
Anyone who knew an ID could see or cancel that attendee's tickets.

**Decision.**
- The attendee ID comes only from the signed-in session. Any attendee ID sent
  in a form is ignored.
- Opening another attendee's request gives "not found" (404), the same as a
  request that doesn't exist.
- PHP sessions use strict mode, get a new session ID at sign-in, and end
  after 30 minutes of inactivity.
- Every POST (sign-in and sign-out included) needs a CSRF token, and sign-out
  only works by POST.
- After sign-in, redirects only go to pages on this site.

**Where.** `src/includes/bootstrap.php`, `src/login.php`, `src/logout.php`,
`src/index.php`, `src/submit.php`, `src/status.php`, `src/cancel.php`.

---

### D-13 One demo password, and no self-registration yet

**Date:** 2026-12-10 · **Status:** Accepted

**Decision.** On first start (and on every `Init_DB.py` run), every demo
attendee except test fixtures gets the same password, `DEMO_ATTENDEE_PASSWORD`
from `.env` (at least 8 characters). `FAN-0024` stays inactive, so the
"inactive" path can be shown.

**Alternatives.**
- A different random password per attendee. Rejected for now: harder to
  demonstrate, and nothing else needs it yet.

**Consequences.** Anyone with the demo password can sign in as any demo
attendee. That's fine for a demo, but not for real users (see D-17).

**Where.** `sql/05_passwords.sh`, `Init_DB.py`, `.env.example`.

---

### D-14 Stop a broken first start instead of running half-built

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** During testing, a demo password that was too short made
`sql/05_passwords.sh` fail halfway through the first start. PostgreSQL then
restarted, saw that its data folder existed, and skipped setup. That left a
database without logins, while `web` and `processor` started anyway with
unclear errors.

**Decision.**
- `sql/00_check_env.sh` runs first and stops setup, before anything is
  created, with a message saying which `.env` value to fix.
- The `db` healthcheck only passes once the `fanfest` schema exists, so `web`
  and `processor` don't start against a half-built database.
- `Init_DB.py` makes the same checks.

**Consequences.** After a failed first start, `web` and `processor` stay at
**Created**, and `docker compose logs db` shows why. The fix is in the README
Troubleshooting table.

**Where.** `sql/00_check_env.sh`, `docker-compose.yml` (`db` healthcheck),
`Init_DB.py`.

---

### D-15 Database admin port on localhost only, and configurable

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** The development machine already runs its own PostgreSQL on port
5432, so the container's port mapping failed.

**Decision.** The `db` port is `127.0.0.1:${DB_PORT_LOCAL:-5432}:5432`, and
`Init_DB.py` reads the same `DB_PORT_LOCAL`. The port is only reachable from
the same computer.

**Where.** `docker-compose.yml`, `.env.example`, `Init_DB.py`.

---

### D-16 Files readable by the containers; processor runs as non-root

**Date:** 2026-12-10 · **Status:** Accepted

**Context.** The uploaded SQL files and processor script were readable only by
their owner (`-rw-------`). The containers run as other users, so PostgreSQL
couldn't read the SQL files. It created an empty database and would never have
run setup again.

**Decision.** The project files are readable by everyone (`644`). The
processor image (`python:3.13-slim`) copies its script with `--chmod=0644` and
runs as a non-root user, `processor`.

**Where.** `processor/Dockerfile`. The fix is in the README Troubleshooting
table.

---

### D-17 Not yet: HTTPS and self-service accounts

**Date:** 2026-12-10 · **Status:** Deferred

**Decision.** The site runs on plain HTTP at `localhost`, so the session
cookie isn't marked `Secure`. There is no registration or password reset; the
operator sets passwords with `set_attendee_password()`.

**Revisit when:** the site runs anywhere other than a developer's own computer.
At that point, add HTTPS in front of `web`, mark the cookie `Secure`, and give
each attendee their own password (replacing D-13).
