# 5. AI Use Log

**Tool:** Claude Code (Anthropic), Claude Opus 5.5 model, in VS Code,
2026-11-21 to 2026-12-11. The AI wrote and edited code and docs and ran tests.
The student made every commit.

| Section | What AI was used for (Didnt have prompts saved for the following sections in this table) | Files |
|---|---|---|
| Database setup | Wrote the script that loads or resets the database | `Init_DB.py` |
| Database schema | Added to the supplied schema: request keys, website views, cancelling by request, sign-in tables and functions | `sql/01_schema.sql` |
| Database security | Wrote the per-app database roles, the password setup and the first-start checks | `sql/00_check_env.sh`, `sql/04_roles.sql`, `sql/05_passwords.sh` |
| Database tests | Wrote the test script for the data rules | `sql/tests/verify.sql` |
| Website | Connected the existing pages to the database and the Redis queue | `src/includes/data.php`, `src/redis.php`, other `src/` pages |
| Sign-in | Wrote the sign-in and sign-out pages and the session handling | `src/login.php`, `src/logout.php`, `src/includes/bootstrap.php` |
| Processor | Wrote its Docker image; changed the supplied processor's cancel call and Redis login | `processor/` |
| Docker setup | Added the PHP Redis extension; added Redis users, database roles, `.env` passwords and a healthcheck to the supplied compose file | `Dockerfile`, `docker-compose.yml`, `.env.example`, `.gitignore` |
| Documentation | Updated Milestone docs 01–03 to match the code; wrote the README, the decision log and this log | `Milestone_1/`, `README.md` |
| Course rules table | Wrote the course-rules table in the data model (section 2.5a): where each of the eight course rules is enforced, why there, and how it is proven, after reading the code it cites. Prompt and output: see [below](#course-rules-table) | `Milestone_1/02_data_model.md` |
| Milestone 2 tests | Wrote the pytest tests T01–T14 and their shared setup. They send real messages through the Redis queue in the website's format, and the processor container decides them. Wrote the Milestone 2 SQL (Q01–Q03, the index test, the campus fragments) and the README section. Ran all of it against the running containers and checked that the demo data was unchanged afterwards. Changed no existing code. Prompt and output: see [below](#milestone-2-tests) | `tests/m2/`, `tests/requirements.txt`, `sql/m2/`, `README.md`, `.gitignore` |
| Milestone 3 Part A | Wrote the four Milestone 3 docs (heterogeneous integration, syllabus coverage, replication, the commit-before-XACK incident), the restart, replication and incident scripts and the replica compose override, and the README section. Ran all three scripts against the running containers. Restart: the confirmed record survived all 4 restarts; the pending probe message was lost on the Redis restart. The AI found the cause in the Redis log (AOF reload rejects MULTI/EXEC blocks with NOPERM) and documented it without changing the configuration. Replication: PASS. Incident: PASS on the second run, after the AI fixed a log-matching bug in its own script. Changed no existing code. Add-on 2: not attempted | `Milestone_3/`, `tests/m3/`, `docker-compose.replica.yml`, `README.md` |
| Staying on track | Checked the work against all milestones and pointed out what was still missing or out of date, such as the database roles and Redis users the architecture called for, the test script the data model cited before it existed, and docs that no longer matched the code | — |
| General help | Gave the pip command to install psycopg; explained why Arch Linux blocks `pip install` into the system Python, and how to use a project virtual environment (the `.venv` folder) instead and select it in VS Code so the import warnings go away; explained how to update the folder with `git pull` | — |

## Prompts and outputs

### Course rules table

**Prompt**

> In Milestone_1/02_data_model.md, add a new section right after section 2.5 called "2.5a Course rules: where each is enforced". The assignment requires that for each of the eight rules below, we document where it is enforced and why there, and the web page alone does not count.
>
> Make a table with one row per rule, using the rule's exact wording as given here:
> 1. Never more confirmed reservations than capacity.
> 2. One confirmed reservation per attendee per event.
> 3. Repeating the same logical request creates no new reservation and uses no extra seat.
> 4. Reservation and capacity stay consistent if processing fails.
> 5. Invalid requests get useful errors and change no valid data.
> 6. The client shows pending, confirmed and rejected as different states.
> 7. A down component never makes an unconfirmed reservation look successful.
> 8. Confirmed records survive the documented app and database restart tests.
>
> Columns: Rule | Where it is enforced (component, plus file/function/constraint) | Why there | How it is proven.
>
> Rules:
> - Read the actual code before writing each row: sql/01_schema.sql, sql/tests/verify.sql, processor/processor.py, src/includes/data.php, src/includes/bootstrap.php, src/status.php, docker-compose.yml, and Milestone_1/01_architecture.md (Failure handling). Only cite files, functions and constraints that really exist.
> - Where section 2.5 or the architecture doc already covers a rule, keep the row short and link to it.
> - For rule 6, say how status_info() and the status page decide between pending (Redis pending mark), confirmed/rejected/cancelled (v_web_request) and failed (dead-letter queue), and that the database result wins.
> - For rule 8, explain the db_data/ and redis_data/ volumes and that the processor commits before XACK. If no restart test exists yet, write "Restart test planned for Milestone 3" in the proof column. Don't claim a test that hasn't been run.
> - Don't change any code, only this doc.
>
> Then add one row to Milestone_1/05_ai_use_log.md saying the AI wrote this course-rules table. do not include timestamps
>
> Show me the diff when you're done.

**Output**

The table itself is in
[section 2.5a of the data model](02_data_model.md#25a-course-rules-where-each-is-enforced).
The AI's reply:

> I added section 2.5a to [02_data_model.md](02_data_model.md#25a-course-rules-where-each-is-enforced), placed between §2.5 and §2.6, and one row to 05_ai_use_log.md with no timestamp. No code changed, nothing is committed, and the full diff is at the end.
>
> - **Rule wording and links:** all eight rules use your exact wording. Rules 1–4 are kept short and link to §2.5 or the architecture doc's Failure handling section. I checked that every file, function, constraint and link in the table exists.
> - **Rule 6:** the database row from `v_web_request` wins. The Redis pending mark is read only when the database has no row for that key. "Failed" comes from the `status=failed` mark the processor sets on that pending entry when it moves the message to the dead-letter queue. The web page never reads the dead-letter queue itself.
> - **Rule 8:** the row covers `db_data/`, `redis_data/` and commit-before-XACK. The proof column says "Restart test planned for Milestone 3." README §4 says what should happen after a restart, but no test checks it.
> - **Proof column:** I only cited tests that exist, and I listed the gaps:
>   - no concurrent load test (rule 1);
>   - no processor-crash test (rule 4);
>   - no automated tests for the web error messages, the dead-letter path or the PHP status logic (rules 5 and 6);
>   - no outage test (rule 7).
> - **Not run:** I cite `verify.sql` the same way §2.5 does, but I didn't run it in this session.
>
> **Possible bug (not changed):** after a session-expired (CSRF) error, the next submit fails once with "Please reload the page and try again." In that case [submit.php:25](../src/submit.php#L25) clears the saved request key to `''`, and [index.php:67](../src/index.php#L67) only makes a new key when the value is null. So the form sends back an empty key. Reloading fixes it, and it doesn't affect any of the eight rules.

The diff that followed the reply is not repeated here. It added the
section 2.5a table and the "Course rules table" row above.

### Milestone 2 tests

**Prompt**

> Milestone Read the repo first (sql/, processor/processor.py, src/includes/data.php, docker-compose.yml, README.md). Don't change existing behavior.
>
> Write T01 to T14 as pytest tests in tests/m2/, connecting to Redis and PostgreSQL through the running containers (use the same message format as data.php and the passwords from .env). Each test prints its evidence: request IDs, outcomes, and seat counts before and after. Put shared setup (connections, a helper to queue a request and wait for its result, a helper to read seat counts) in tests/m2/conftest.py. Add pytest, redis and psycopg to a tests/requirements.txt.
>
> Tests:
> - test_t01_concurrency: create a test event with 5 seats, send 20+ overlapping requests from distinct attendees through the Redis stream, then assert exactly 5 confirmed and print every outcome, the confirmed count and the remaining capacity.
> - test_t02_same_request: same request_key twice; one reservation, no extra seat.
> - test_t03_same_attendee: two different requests from one attendee for one event; only one confirmed.
> - test_t04_transaction_failure: force an error inside the reservation transaction (e.g. a SAVEPOINT or bad input that fails after the lock); assert no seat or count changed. Skip with pytest.skip if it isn't quick.
> - test_t05_unknown_event, test_t06_unknown_attendee, test_t07_malformed: print the result (DLQ entry or error) and assert seat counts didn't change.
> - test_t08_processor_stopped: use subprocess to run docker compose stop processor, queue requests, assert they're still pending, run docker compose start processor, assert they're decided.
> - test_t09_redelivery: resend a message whose request_key was already processed; same result, no extra seat.
> - test_t10_cancel: cancel one confirmed reservation; status cancelled, exactly one seat back.
> - test_t11_repeat_cancel: repeat and overlapping cancels of the same reservation; seat returned once.
> - test_t12_cancel_on_full: cancel on a full event while another attendee requests a seat; no overselling, print the processing order.
> - test_t13_bad_cancel: cancel an unknown request and a rejected one; no capacity increase.
> - test_t14_cancel_failure: force a failure during a cancel, then retry; consistent state, no double return. Skip with pytest.skip if it isn't quick.
>
> Clean up test events and requests after each test so the demo data stays as it was.
>
> Also write:
> - sql/m2/q01_q03.sql: Q01 a join with a filter, Q02 an aggregate report, Q03 a query combining the campus fragments.
> - sql/m2/index_test.sql: generate enough fictional rows, EXPLAIN ANALYZE before and after one justified index, print the dataset size.
> - sql/m2/fragments.sql: split events by campus into north and south fragments, prove they're disjoint, complete and reconstructable, then run one campus query and one cross-campus query.
>
> Add a "Milestone 2 tests" section to README.md with the exact commands, including: pytest -s -v tests/m2/ | tee tests/m2/results.txt
> Add a row to Milestone_1/05_ai_use_log.md for this work.
> Also add this prompt into the ai use log aswell as any output that you can realisticly put in it
> Tell me the command for each file as soon as it's written so I can run it.

**Output**

Files the AI wrote (no existing code was changed):

| File | Contents |
|---|---|
| `tests/requirements.txt` | pytest, redis, psycopg |
| `tests/m2/conftest.py` | Connections (from `.env`). Helpers to queue a request or cancel in the same format and order as `enqueue()` in `data.php`, wait for the processor's result, and read seat counts. Clean-up after each test, and a check at the end of the session that the database and Redis are as they were. |
| `tests/m2/test_t01_t04_requests.py`, `test_t05_t09_failures.py`, `test_t10_t14_cancels.py` | T01–T14 |
| `sql/m2/fragments.sql`, `sql/m2/q01_q03.sql`, `sql/m2/index_test.sql` | The Milestone 2 SQL |
| `README.md` | "Milestone 2 tests" section with the commands |
| `.gitignore` | `.pytest_cache/` |

The AI ran every file against the running containers. Results of the last
full run (`pytest -s -v tests/m2/`): **14 passed in 14.41 s**, then
`unchanged: the demo data is as it was before the tests`. The README command
saves the full printed evidence to `tests/m2/results.txt`.

| Test | What the run showed |
|---|---|
| T01 | 22 requests sent at the same moment for 5 seats: 5 `ACCEPTED` ("Seat 1 of 5" to "Seat 5 of 5"), 17 `REJECTED_CAPACITY`, 0 seats left, 5 reservation rows |
| T02 | The same request_key sent twice at once: both copies answered with the same request, 1 row, 1 seat |
| T03 | Two requests from one attendee: one `ACCEPTED`, one `REJECTED_DUPLICATE`, 1 seat |
| T04 | (A) Bad channel, as `fanfest_processor`: the function locks the event, then the insert fails the CHECK (SQLSTATE 23514). Nothing changed. (B) SAVEPOINT, reserve (count 1 inside the transaction), forced error, rollback: count back to 0. (C) The same key through the queue: `ACCEPTED` once. |
| T05, T06 | Unknown event and unknown attendee: DLQ `unknown_reference`, the pending hash says `failed`, and all seat and row counts are unchanged |
| T07 | 12 malformed messages (not JSON, no payload, schema_version 2, unknown type, bad key, bad attendee code, missing event, bad channel, time in the future, over 4 KiB, text target id, ...): 12 DLQ entries, each with the expected code. Nothing changed. |
| T08 | With the processor stopped, 3 requests stayed unread, their pending hash said `pending`, and they had no database row. After `docker compose start processor`: 3 `ACCEPTED`. |
| T09 | The same payload sent again after processing: same REQ id and outcome, 1 row, no extra seat |
| T10 | Cancel: `CANCELLED`, the website status is `cancelled`, 1 seat back |
| T11 | 4 cancels at once (one key twice, two other keys), then the first again: one cancellation row, 1 seat back, the other attendee's seat untouched. Over two runs, either a unique key or the repeated key released the seat. Only the winning key's messages get `CANCELLED`; all the others get `ALREADY_CANCELLED`. |
| T12 | On a full 3-seat event: request queued first → `REJECTED_CAPACITY`, then the cancel (2/3). Cancel queued first → request `ACCEPTED` (3/3). Both at once → consistent with the order the processor took them. Never over 3. |
| T13 | Unknown request → DLQ `unknown_reference`. Rejected request → `REJECTED_NOT_ACCEPTED`. Someone else's seat → `REJECTED_NOT_OWNER`. Capacity unchanged. |
| T14 | Cancel inside a transaction (count 0 inside), forced error, rollback: the seat is kept. Retry through the queue with the same key: `CANCELLED`. The same message again: `CANCELLED`, still one cancellation row, 1 seat back in total. |

SQL results:

- **fragments.sql:** North 3 events + South 2 = 5, and all 5 checks pass
  (disjoint, complete ×2, reconstructable ×2). The North-only query lists 2
  events with seats left. The cross-campus query lists 13 attendees with seats
  on both campuses.
- **q01_q03.sql:** Q01 lists the 16 WWE History Night seats. In Q02, accepted
  minus cancelled equals the seats held for every event. Q03 gives North 38/68
  seats, South 14/55, total 52/123, and the fragments match the live table.
- **index_test.sql:** 250,062 requests (30 MB table, 29 MB indexes). The
  10-minute window returns 56 rows. Before the index: Parallel Seq Scan,
  9.4 ms, 3,923 pages. After an index on `requested_at`: Bitmap Index Scan,
  0.036 ms, 58 pages (about 260× faster). Everything was rolled back, and the
  identity sequences didn't move.

Notes from the AI's reply:

> - T04 and T14 force the failure by calling the decision functions directly inside a transaction they then fail, and retry through the queue. They don't kill the processor in the middle of a transaction, so pytest.skip wasn't needed.
> - T01 sends 22 requests at the same moment, but there is one processor container (`container_name` in docker-compose.yml means it can't be scaled), so the queue hands them to the database one at a time. The event row lock that protects capacity when several processors run isn't tested here with two processors at once.
> - Request numbers keep going up after the tests (PostgreSQL never reuses identity values), and `fragments.sql` keeps its `fanfest_frag` schema for Q03. Otherwise the database and Redis were compared before and after: identical.
>
> **Possible bug (not changed):** `enqueue()` in [data.php](../src/includes/data.php#L417) does the XADD first and writes the `fanfest:pending:{key}` hash only afterwards. If the processor finishes the message in between, the hash is written after the processor has already deleted it, or after it found no hash to mark `failed`. For a decided request that doesn't show, because the database row wins. But a dead-lettered request would show **Pending** instead of **Failed** until the hash expires 7 days later. The tests send in the same order and didn't hit it (T05 and T06 read `status: failed`). Writing the hash before the XADD, and adding `stream_id` to it afterwards, would close the gap.
