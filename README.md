# Campus Fan Fest Reservation System

Attendees sign in and request a seat at a Fan Fest event. The request goes into
a queue. A background processor then confirms it or rejects it (for example if
the event is full). Attendees can also cancel a confirmed seat.

Four Docker containers make up the system:

| Container | What it does |
|---|---|
| `reservation_web` | PHP website at http://localhost:8888 |
| `reservation_redis` | Redis queue that holds requests until they are processed |
| `reservation_processor` | Python worker that takes requests off the queue and decides them |
| `reservation_db` | PostgreSQL database: events, attendees, requests, seats |

The design is described in [Milestone_1/](Milestone_1/).

All commands below are for a bash shell (Linux, macOS, or WSL / Git Bash on
Windows). Run them from the project folder.

---

## 1. Setup (once)

You need **Docker** with Compose v2. Check it with `docker compose version`.

```bash
git clone https://github.com/Seamus-Hennigan/Reservation_System.git
cd Reservation_System
cp .env.example .env
```

Open `.env` and replace every `change-me-...` value:

- Use only letters, digits, `-` and `_` (no spaces, quotes or `$`).
- To make a random password, run `openssl rand -hex 16` and paste the result.
- `DEMO_ATTENDEE_PASSWORD` is the sign-in password for every demo attendee.
  Choose one you can type; it must be at least 8 characters.
- If PostgreSQL already runs on your computer, it is using port 5432. Set
  `DB_PORT_LOCAL=5433` so the two don't clash.

`.env` is git-ignored. Never commit it.

> The database reads `.env` **only on its first start**, when the `db_data/`
> folder doesn't exist yet. If you change passwords later, see
> [Reset the data](#reset-the-data).

---

## 2. Start

```bash
docker compose up -d --build
docker compose ps
```

The first start takes a minute or two. Docker builds the images, and the
database loads `sql/01_schema.sql` through `sql/05_passwords.sh`. The system is
ready when `docker compose ps` shows `reservation_db` and `reservation_redis`
as **(healthy)** and `reservation_web` and `reservation_processor` as **Up**.

Open **http://localhost:8888** and sign in:

| Field | Value |
|---|---|
| Email or attendee ID | `avery.quinlan@fanfest.example` or `FAN-0001` |
| Password | the `DEMO_ATTENDEE_PASSWORD` from your `.env` |

Every attendee from `FAN-0001` to `FAN-0023` can sign in with the same password.
`FAN-0024` is inactive on purpose.

**Later starts:** `docker compose up -d`. Add `--build` only if you changed
`Dockerfile` or anything in `processor/`. Changes to PHP files in
`src/` show up straight away, with no restart.

---

## 3. Test

### Database tests

```bash
docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/tests/verify.sql'
```

This runs [sql/tests/verify.sql](sql/tests/verify.sql). It checks the seed
data, the seat rules (no overbooking, no duplicate seats, no editing history),
cancellation, duplicate-request handling, database permissions and sign-in.

- **Pass:** 22 lines with `PASS`. The last line is
  `All checks passed. (Rolled back: no data was changed.)`
- **Fail:** the run stops at `ERROR: FAIL ...` and exits with a non-zero code.

The tests run inside a transaction that is rolled back, so they never change
your data.

### Try it in the browser

Sign in as `FAN-0001` (Avery Quinlan), then:

1. **Request a seat:** choose *Miami Heat Fan Watch Party* and click **Send
   request**. The status page shows **Pending**, then **Confirmed** after a few
   seconds (it reloads itself). The event's seat count goes up by one.
2. **Duplicate:** request *San Francisco 49ers Fan Watch Party* (Avery already
   has a seat there). Result: **Rejected**, with the reason "Attendee already
   holds a reservation for this event".
3. **Cancel:** open the Heat request from the ticket wallet and click **Cancel
   reservation**. Result: **Cancelled**, and the seat count goes back down.
4. **Full event:** *WWE History Night* shows **Sold out**.
5. **Sign out:** use the button in the top bar. Then try a wrong password:
   - Wrong password: "That email or attendee ID and password don't match."
   - 5 wrong passwords in a row: "Too many wrong passwords. This account is
     locked for 15 minutes."
   - `FAN-0024`: "This account is inactive. Please contact the box office."

These steps add rows to the database. To get the original demo data back, see
[Reset the data](#reset-the-data).

### Watch the logs

```bash
docker compose logs -f processor   # each request the processor takes, decides and acknowledges
tail -f logs/error.log             # website events: sign-in, submit, cancel (and any PHP errors)
```

Press `Ctrl+C` to stop following a log.

---

## Milestone 2 tests

These run against the live system, so start it first (section 2). The Python
tests send real messages through the Redis queue, and the processor container
decides them. Each test prints its evidence: request IDs, outcomes, and seat
counts before and after.

### Python tests (T01–T14)

Once, to install pytest and the Redis and PostgreSQL clients:

```bash
python3 -m venv .venv              # skip if .venv already exists
source .venv/bin/activate
pip install -r tests/requirements.txt
```

Run all 14 and save the output:

```bash
source .venv/bin/activate
pytest -s -v tests/m2/ | tee tests/m2/results.txt
```

- **Pass:** the last line is `14 passed`. Just above it is
  `unchanged: the demo data is as it was before the tests`.
- It takes about 15 seconds. T08 stops the processor container for a few
  seconds, then starts it again.
- One file or one test:
  `pytest -s -v tests/m2/test_t01_t04_requests.py` or
  `pytest -s -v tests/m2/test_t10_t14_cancels.py::test_t12_cancel_on_full`

| File | Tests |
|---|---|
| [test_t01_t04_requests.py](tests/m2/test_t01_t04_requests.py) | T01 concurrency (22 requests, 5 seats), T02 same request_key twice, T03 same attendee twice, T04 failure inside the reservation transaction |
| [test_t05_t09_failures.py](tests/m2/test_t05_t09_failures.py) | T05 unknown event, T06 unknown attendee, T07 malformed messages, T08 processor stopped, T09 redelivery |
| [test_t10_t14_cancels.py](tests/m2/test_t10_t14_cancels.py) | T10 cancel, T11 repeated and overlapping cancels, T12 cancel on a full event, T13 bad cancels, T14 failure during a cancel, then retry |

How the tests connect (see [tests/m2/conftest.py](tests/m2/conftest.py)):

- Passwords come from `.env`.
- **PostgreSQL:** `localhost:$DB_PORT_LOCAL` as `DB_USER`, the same as
  `Init_DB.py`. T04 also signs in as `fanfest_processor`.
- **Redis:** it has no host port, so the tests look up the container's address
  with `docker inspect`. This works with Docker on Linux. On Docker Desktop
  (macOS or Windows), set `M2_REDIS_HOST` and `M2_REDIS_PORT` to an address
  that reaches Redis. The tests send as the `web` user (the website's rights)
  and read the queue as `admin`.

**Clean-up:** each test makes its own `[TEST FIXTURE]` events (codes
`TST-M2-...`) and uses temporary attendees `TST-9001` to `TST-9025`. Afterwards
it deletes them with their requests, seats, cancellations and Redis entries, so
the demo data is left as it was. Request numbers (`REQ-n`) still go up, because
PostgreSQL never reuses them. Reset Option A starts the numbering again.

### SQL (fragments, Q01–Q03, index test)

Run them in this order. Q03 reads the fragments that `fragments.sql` builds.

```bash
docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/m2/fragments.sql'
docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/m2/q01_q03.sql'
docker exec reservation_db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -f /docker-entrypoint-initdb.d/m2/index_test.sql'
```

| File | What it shows |
|---|---|
| [fragments.sql](sql/m2/fragments.sql) | Splits `event` by campus into `fanfest_frag.event_north` and `fanfest_frag.event_south`, and proves the split is disjoint, complete and reconstructable (5 lines with `PASS`). Then it runs one North Campus query and one cross-campus query. The fragments are kept for Q03. Run the file again to refresh them. |
| [q01_q03.sql](sql/m2/q01_q03.sql) | Q01 is a join with a filter: the door list for one event. Q02 is an aggregate: requests, outcomes and seats per event. Q03 combines the two campus fragments, per campus and in total. |
| [index_test.sql](sql/m2/index_test.sql) | Generates 250,000 fictional requests and prints the dataset size. Then it runs EXPLAIN ANALYZE before and after an index on `reservation_request(requested_at)` and prints a summary. Everything is rolled back afterwards. |

---

## Milestone 3 tests

Bash scripts that drive the running containers with `docker exec` (no Python
needed). Start the system first (section 2). Each script uses its own
`[TEST FIXTURE]` event (`TST-M3-...`) and temporary attendees `TST-9101` to
`TST-9103`, and deletes them afterwards. Each prints `RESULT: PASS` or
`RESULT: FAIL` and exits non-zero on failure.

```bash
bash tests/m3/restart_tests.sh | tee tests/m3/restart_results.txt        # about 30 s; restarts all 4 containers
bash tests/m3/replication.sh   | tee tests/m3/replication_results.txt    # about 15 s; stops Redis for about 8 s
bash tests/m3/incident.sh      | tee tests/m3/incident_results.txt       # about 45 s; kills the processor once
```

| Script | What it does | Doc |
|---|---|---|
| [restart_tests.sh](tests/m3/restart_tests.sh) | Makes one confirmed reservation and leaves one message pending, then runs `docker compose restart` on web, processor, db and redis one at a time. After each restart it prints whether both survived. It also prints the Redis persistence settings. | [03_replication.md](Milestone_3/03_replication.md#finding-from-the-restart-test-the-aof-doesnt-replay-multiexec-blocks) (finding) |
| [replication.sh](tests/m3/replication.sh) | Starts a temporary Redis replica ([docker-compose.replica.yml](docker-compose.replica.yml)), writes labeled keys, reads them on the replica, stops the primary, and shows what the replica still serves. Then it restores everything. | [03_replication.md](Milestone_3/03_replication.md) |
| [incident.sh](tests/m3/incident.sh) | Kills the processor after the database commit and before XACK, then shows the message being reclaimed and `request_key` preventing a double booking | [04_incident_ric_flair.md](Milestone_3/04_incident_ric_flair.md) |

Results of the runs on 2026-12-11: `restart_results.txt` **FAIL** (the
confirmed record survived all 4 restarts; the pending probe message was lost
on the Redis restart, see the finding), `replication_results.txt` **PASS**,
`incident_results.txt` **PASS**.

Milestone 3 docs: [01 heterogeneous integration](Milestone_3/01_heterogeneous_integration.md),
[02 syllabus coverage](Milestone_3/02_syllabus_coverage.md),
[03 replication](Milestone_3/03_replication.md),
[04 incident](Milestone_3/04_incident_ric_flair.md),
[05 website screenshots](Milestone_3/05_screenshots.md).

---

## 4. Stop

```bash
docker compose down
```

This stops and removes the containers. Your data stays in `db_data/` and
`redis_data/`, and `docker compose up -d` brings everything back as it was.

---

## Reset the data

**Option A: reload the demo data** while the system is running. This needs
Python 3.

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
python Init_DB.py
```

[Init_DB.py](Init_DB.py) asks before it runs (add `--yes` to skip the
question). It deletes all requests and seats and reloads the demo data. It also
applies the passwords from `.env` again: `DB_WEB_PASSWORD`,
`DB_PROCESSOR_PASSWORD` and `DEMO_ATTENDEE_PASSWORD`. It connects on
`localhost:$DB_PORT_LOCAL`.

**Option B: start completely fresh.** This also clears the queue and picks up
every value in `.env`, including `DB_PASSWORD`:

```bash
docker compose down
sudo rm -rf db_data redis_data     # these folders are created by Docker and owned by root
docker compose up -d --build
```

---

## Troubleshooting

| Problem | Fix |
|---|---|
| `failed to bind host port 127.0.0.1:5432/tcp: address already in use` | Another PostgreSQL is using port 5432. Set `DB_PORT_LOCAL=5433` in `.env`, then run `docker compose up -d`. |
| Port 8888 is taken | Change `"127.0.0.1:8888:80"` in `docker-compose.yml` to another port, such as `"127.0.0.1:8080:80"`. |
| `required variable ... is missing a value` | A value is missing from `.env`. Compare it with `.env.example`. |
| `reservation_web` and `reservation_processor` stay at **Created**, and `reservation_db` is unhealthy | The first start of the database failed. Run `docker compose logs db \| grep fanfest:` to see why (for example, `DEMO_ATTENDEE_PASSWORD` is too short). Fix `.env`, then use Reset Option B. |
| Sign-in or the website stops working after you edit passwords in `.env` | The database still has the old passwords. Run `docker compose up -d`, then `python Init_DB.py --yes` (Option A). If you changed `DB_PASSWORD`, use Option B instead. |
| `Permission denied` on a file in `sql/` in the database log | Run `chmod 644 sql/*.sql sql/*.sh sql/tests/*.sql`, then use Reset Option B. |

### Admin access

```bash
docker exec -it reservation_db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'   # PostgreSQL as the superuser
docker exec -it reservation_redis redis-cli --user admin --askpass                  # Redis; enter REDIS_ADMIN_PASSWORD
```

---

## Project layout

| Path | Contents |
|---|---|
| [src/](src/) | Website (PHP): pages, sign-in, the code that puts requests on the queue |
| [processor/](processor/) | Queue worker (Python) and its Dockerfile |
| [sql/](sql/) | Database setup, run in name order on the first start: env check, schema, demo data, roles, passwords |
| [sql/tests/verify.sql](sql/tests/verify.sql) | Database tests |
| [tests/m2/](tests/m2/), [sql/m2/](sql/m2/) | Milestone 2 tests T01–T14 (pytest), and the Milestone 2 SQL: Q01–Q03, the index test and the campus fragments (see [Milestone 2 tests](#milestone-2-tests)) |
| [tests/m3/](tests/m3/), [Milestone_3/](Milestone_3/), [docker-compose.replica.yml](docker-compose.replica.yml) | Milestone 3 restart, replication and incident scripts with their saved output, the Milestone 3 docs and the [website screenshots](Milestone_3/05_screenshots.md) (see [Milestone 3 tests](#milestone-3-tests)) |
| [Init_DB.py](Init_DB.py) | Reloads the database (Reset Option A) |
| [docker-compose.yml](docker-compose.yml), [Dockerfile](Dockerfile) | Container setup |
| [.env.example](.env.example) | Template for `.env` |
| [Milestone_1/](Milestone_1/) | Architecture, data model and message contract docs, the [decision log](Milestone_1/04_decision_log.md) and the [AI use log](Milestone_1/05_ai_use_log.md) |
