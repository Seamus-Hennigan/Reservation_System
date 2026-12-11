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
| [Init_DB.py](Init_DB.py) | Reloads the database (Reset Option A) |
| [docker-compose.yml](docker-compose.yml), [Dockerfile](Dockerfile) | Container setup |
| [.env.example](.env.example) | Template for `.env` |
| [Milestone_1/](Milestone_1/) | Architecture, data model and message contract docs, the [decision log](Milestone_1/04_decision_log.md) and the [AI use log](Milestone_1/05_ai_use_log.md) |
