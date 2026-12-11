"""
Shared setup for the Milestone 2 tests (T01-T14).

The tests drive the running containers the same way the real parts do:

  * A request or cancel goes onto the Redis stream fanfest:requests as the Redis
    ACL user `web`, in exactly the format src/includes/data.php uses: XADD of the
    JSON payload, then the fanfest:pending:{key} hash and the attendee's pending
    set (enqueue() in data.php).
  * The processor container (processor/processor.py) decides it in PostgreSQL.
  * The tests then read what happened: the decision from PostgreSQL and from the
    processor's log (docker compose logs processor), dead letters from
    fanfest:requests:dlq, and seat counts from fanfest.event.

Connections use the passwords in .env (the shell's own variables win, as in
Init_DB.py):
  PostgreSQL  localhost:$DB_PORT_LOCAL as $DB_USER, the superuser (like Init_DB.py),
              so the tests can create and delete their own test events.
              T04 also connects as fanfest_processor ($DB_PROCESSOR_PASSWORD).
  Redis       user `web` to send (the website's rights) and user `admin` to read
              the queue and clean up. Redis has no host port, so the tests use the
              container's address on the Docker network (docker inspect). Set
              M2_REDIS_HOST / M2_REDIS_PORT to use another address.

Clean-up: every test makes its own [TEST FIXTURE] events (codes TST-M2-...).
After each test the `m2` fixture deletes those events with their requests, seats
and cancellations, and every Redis entry the test wrote (pending hashes, stream
entries, dead letters). The temporary attendees TST-9001..TST-9025 are deleted at
the end of the session, which then checks that the database and Redis are back
to how they were before the tests. PostgreSQL never hands out an identity value
twice, so new request ids (REQ-n) still continue from a higher number.
"""
from __future__ import annotations

import inspect
import json
import os
import re
import secrets
import subprocess
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

import psycopg
import pytest
import redis

ROOT = Path(__file__).resolve().parents[2]

# Names from the message contract (Milestone_1/03_message_contract.md), the same
# as in src/includes/data.php and processor/processor.py.
STREAM = "fanfest:requests"
DLQ_STREAM = "fanfest:requests:dlq"
GROUP = "processors"
STREAM_MAXLEN = 100_000          # FF_STREAM_MAXLEN
PENDING_TTL = 7 * 24 * 3600      # FF_PENDING_TTL
MAX_PAYLOAD = 4096               # FF_MAX_PAYLOAD
TYPE_REQUEST = "reservation.requested"
TYPE_CANCEL = "reservation.cancel_requested"
UUID4_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")

TEST_EVENT_PREFIX = "TST-M2-"
TEST_ATTENDEES = [f"TST-{n}" for n in range(9001, 9026)]   # 25 temporary attendees


def pending_key(request_key: str) -> str:
    return f"fanfest:pending:{request_key}"


def attendee_key(attendee_code: str) -> str:
    return f"fanfest:attendee:{attendee_code}:pending"


def new_key() -> str:
    """A request_key as the website makes them: a lower-case UUID v4."""
    return str(uuid.uuid4())


def utc_now_ms() -> str:
    """Same format as utc_now_ms() in data.php: 2026-12-10T21:04:05.123Z"""
    now = datetime.now(timezone.utc)
    return now.strftime("%Y-%m-%dT%H:%M:%S.") + f"{now.microsecond // 1000:03d}Z"


def sid_tuple(stream_id: str) -> tuple[int, int]:
    ms, seq = stream_id.split("-")
    return int(ms), int(seq)


# ---------------------------------------------------------------------------
# Settings and connections
# ---------------------------------------------------------------------------
def load_env() -> dict[str, str]:
    """KEY=VALUE pairs from .env, read the way Init_DB.py reads them; the shell's variables win."""
    env: dict[str, str] = {}
    path = ROOT / ".env"
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip().strip('"').strip("'")
    env.update(os.environ)
    return env


ENV = load_env()
REQUIRED = ("DB_NAME", "DB_USER", "DB_PASSWORD", "DB_PROCESSOR_PASSWORD",
            "REDIS_WEB_PASSWORD", "REDIS_ADMIN_PASSWORD")


def docker(*args: str, timeout: float = 60) -> subprocess.CompletedProcess:
    """Run the docker CLI in the project folder (so `docker compose` finds the compose file and .env)."""
    return subprocess.run(["docker", *args], cwd=ROOT, capture_output=True, text=True, timeout=timeout)


def pg_conninfo(user: str, password: str) -> dict:
    return {
        "host": ENV.get("DB_HOST_LOCAL", "localhost"),
        "port": ENV.get("DB_PORT_LOCAL", "5432"),
        "dbname": ENV["DB_NAME"],
        "user": user,
        "password": password,
        "connect_timeout": 5,
        "application_name": "fanfest-m2-tests",
    }


def redis_address() -> tuple[str, int]:
    port = int(ENV.get("M2_REDIS_PORT", "6379"))
    if ENV.get("M2_REDIS_HOST"):
        return ENV["M2_REDIS_HOST"], port
    p = docker("inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}",
               "reservation_redis", timeout=15)
    ips = p.stdout.split()
    if p.returncode != 0 or not ips:
        pytest.exit("Can't find the Redis container (docker inspect reservation_redis). "
                    "Start the system first: docker compose up -d", returncode=2)
    return ips[0], port


def redis_client(user: str, password: str) -> redis.Redis:
    host, port = redis_address()
    # Don't send CLIENT SETINFO on connect: the `web` ACL user may not run it
    # (the website's phpredis never sends it either).
    if "driver_info" in inspect.signature(redis.Redis.__init__).parameters:
        quiet = {"driver_info": None}
    else:
        quiet = {"lib_name": None, "lib_version": None}
    return redis.Redis(host=host, port=port, username=user, password=password,
                       decode_responses=True, socket_timeout=10, socket_connect_timeout=5, **quiet)


# ---------------------------------------------------------------------------
# What a test sends and what comes back
# ---------------------------------------------------------------------------
@dataclass
class Sent:
    kind: str                         # "request", "cancel" or "raw"
    stream_id: str                    # id XADD returned
    payload: str | None
    request_key: str | None = None
    attendee_code: str | None = None
    event_code: str | None = None
    target_request_id: int | None = None
    label: str | None = None          # free text for the printout (T07 cases)


@dataclass
class Result:
    sent: Sent
    state: str                        # "decided" or "dead_lettered"
    outcome: str                      # ACCEPTED, REJECTED_..., CANCELLED, ... or the DLQ error code
    request_id: int | None = None
    detail: str | None = None
    order: int = 0                    # position among the processor's decisions since the test began
    decided_at: str | None = None     # processor log timestamp
    dlq_id: str | None = None
    dlq_entry: dict = field(default_factory=dict)

    @property
    def req(self) -> str:
        return f"REQ-{self.request_id}" if self.request_id else "-"


@dataclass(frozen=True)
class Seats:
    event: str
    capacity: int
    reserved: int                     # event.reserved_count
    rows: int                         # reservation rows for the event (must equal reserved)

    @property
    def left(self) -> int:
        return self.capacity - self.reserved

    def __str__(self) -> str:
        return (f"{self.event}: {self.reserved}/{self.capacity} reserved, "
                f"{self.left} left (reservation rows: {self.rows})")


# ---------------------------------------------------------------------------
# The per-test helper
# ---------------------------------------------------------------------------
class M2:
    """Send messages like the website, wait for the processor, read seats and outcomes, clean up."""

    def __init__(self, name: str, pg: psycopg.Connection, r_web: redis.Redis, r_admin: redis.Redis,
                 attendees: list[str]):
        self.name = name
        self.pg = pg
        self.r_web = r_web
        self.r_admin = r_admin
        self.attendees = attendees
        self.events: list[str] = []
        self.sent: list[Sent] = []
        self._lock = threading.Lock()
        self.started = datetime.now(timezone.utc) - timedelta(seconds=2)
        last = r_admin.xrevrange(DLQ_STREAM, count=1)
        self.dlq_start = last[0][0] if last else "0-0"

    new_key = staticmethod(new_key)

    # --- printing ----------------------------------------------------------
    def title(self, text: str) -> None:
        print(f"\n=== {text} ===")

    def show_seats(self, label: str, seats: Seats) -> None:
        print(f"  seats {label + ':':<9} {seats}")

    def show(self, results: list[Result], heading: str | None = None) -> None:
        if heading:
            print(f"  {heading}")
        print(f"    {'#':>3}  {'request':<10} {'attendee':<9} {'kind':<7} {'outcome':<27} detail")
        for r in sorted(results, key=lambda r: r.order):
            s = r.sent
            what = s.label or s.event_code or (f"cancel REQ-{s.target_request_id}" if s.target_request_id else "")
            if s.label == "resent":
                what = f"resent ({s.event_code or f'cancel REQ-{s.target_request_id}'})"
            detail = (r.detail or "").splitlines()[0] if r.detail else ""   # drop PostgreSQL's CONTEXT line
            print(f"    {r.order:>3}  {r.req:<10} {s.attendee_code or '-':<9} {s.kind:<7} {r.outcome:<27} {detail}")
            print(f"         key={s.request_key or '-'} stream={s.stream_id} {what}")

    def show_dlq(self, result: Result) -> None:
        e = result.dlq_entry
        print(f"  DLQ entry {result.dlq_id}: error={e.get('error')!r} detail={e.get('detail')!r} "
              f"stream_id={e.get('stream_id')}")
        print(f"    payload={e.get('payload')!r}")

    def show_snapshot(self, label: str, snap: dict) -> None:
        held = sum(snap["seats"].values())
        print(f"  {label + ':':<8} {len(snap['seats'])} events, {held} seats held in total, "
              f"{snap['reservations']} reservations, {snap['requests']} requests, "
              f"{snap['cancellations']} cancellations")

    # --- test data ---------------------------------------------------------
    def new_event(self, capacity: int, label: str, campus: str = "North Campus") -> str:
        """A [TEST FIXTURE] event (hidden from the website), deleted after the test."""
        code = f"{TEST_EVENT_PREFIX}{label}-{secrets.token_hex(2).upper()}"
        self.pg.execute(
            """INSERT INTO fanfest.event (event_code, event_name, location_id, capacity, starts_at,
                                          registration_open, dataset_kind)
               SELECT %s, %s, location_id, %s, now() + interval '30 days', true, 'TEST_FIXTURE'
                 FROM fanfest.campus_location WHERE location_name = %s""",
            (code, f"[TEST FIXTURE] M2 {label} {code}", capacity, campus))
        self.events.append(code)
        return code

    def event_exists(self, code: str) -> bool:
        return self.pg.execute("SELECT 1 FROM fanfest.event WHERE event_code = %s", (code,)).fetchone() is not None

    def attendee_exists(self, code: str) -> bool:
        return self.pg.execute("SELECT 1 FROM fanfest.attendee WHERE attendee_code = %s",
                               (code,)).fetchone() is not None

    # --- sending (same format and steps as data.php) -------------------------
    def request_message(self, attendee: str, event_code: str, key: str | None = None) -> dict:
        """The message submit_reservation() in data.php builds."""
        return {
            "schema_version": 1,
            "type": TYPE_REQUEST,
            "request_key": key or new_key(),
            "attendee_code": attendee,
            "event_code": event_code,
            "channel": "web",
            "submitted_at": utc_now_ms(),
            "producer": "web",
        }

    def cancel_message(self, attendee: str, target_request_id: int, key: str | None = None) -> dict:
        """The message submit_cancellation() in data.php builds."""
        return {
            "schema_version": 1,
            "type": TYPE_CANCEL,
            "request_key": key or new_key(),
            "attendee_code": attendee,
            "target_request_id": target_request_id,
            "channel": "web",
            "submitted_at": utc_now_ms(),
            "producer": "web",
        }

    def send_request(self, attendee: str, event_code: str, key: str | None = None) -> Sent:
        """Queue a reservation request the way the website does."""
        msg = self.request_message(attendee, event_code, key)
        return self._enqueue("request", msg, {
            "status": "pending",
            "type": TYPE_REQUEST,
            "attendee_code": attendee,
            "event_code": event_code,
            "submitted_at": msg["submitted_at"],
        })

    def send_cancel(self, attendee: str, target_request_id: int, key: str | None = None) -> Sent:
        """Queue a cancel the way the website does (the website itself only offers it for your own confirmed seats)."""
        msg = self.cancel_message(attendee, target_request_id, key)
        return self._enqueue("cancel", msg, {
            "status": "cancellation_requested",
            "type": TYPE_CANCEL,
            "attendee_code": attendee,
            "target_request_id": str(target_request_id),
            "submitted_at": msg["submitted_at"],
        })

    def _enqueue(self, kind: str, msg: dict, pending: dict) -> Sent:
        # json_encode($message, JSON_UNESCAPED_SLASHES): compact, non-ASCII escaped, '/' not escaped
        payload = json.dumps(msg, separators=(",", ":"))
        assert len(payload.encode()) <= MAX_PAYLOAD, "payload larger than 4 KiB"
        sid = self.r_web.xadd(STREAM, {"payload": payload}, maxlen=STREAM_MAXLEN, approximate=True)
        sent = Sent(kind, sid, payload, msg["request_key"], msg["attendee_code"],
                    msg.get("event_code"), msg.get("target_request_id"))
        self._track(sent)
        key, code = msg["request_key"], msg["attendee_code"]
        pipe = self.r_web.pipeline(transaction=False)          # $r->multi(Redis::PIPELINE)
        pipe.hset(pending_key(key), mapping={**pending, "stream_id": sid})
        pipe.expire(pending_key(key), PENDING_TTL)
        pipe.sadd(attendee_key(code), key)
        pipe.expire(attendee_key(code), PENDING_TTL)
        pipe.execute()
        return sent

    def send_raw(self, fields: dict, label: str) -> Sent:
        """XADD stream fields as given, with no pending hash: what a broken or hostile producer could send."""
        sid = self.r_web.xadd(STREAM, fields, maxlen=STREAM_MAXLEN, approximate=True)
        payload = fields.get("payload")
        key = attendee = None
        try:
            loose = json.loads(payload) if payload else None
            if isinstance(loose, dict):
                k = loose.get("request_key")
                key = k if isinstance(k, str) and UUID4_RE.match(k) else None
                a = loose.get("attendee_code")
                attendee = a if isinstance(a, str) else None
        except ValueError:
            pass
        sent = Sent("raw", sid, payload, key, attendee, label=label)
        self._track(sent)
        return sent

    def resend(self, sent: Sent) -> Sent:
        """XADD the exact same payload again. To the processor this is the same as a redelivery."""
        sid = self.r_web.xadd(STREAM, {"payload": sent.payload}, maxlen=STREAM_MAXLEN, approximate=True)
        again = Sent(sent.kind, sid, sent.payload, sent.request_key, sent.attendee_code,
                     sent.event_code, sent.target_request_id, label="resent")
        self._track(again)
        return again

    def at_once(self, *senders) -> list[Sent]:
        """Run the senders in parallel threads released together by a barrier, like simultaneous clicks."""
        barrier = threading.Barrier(len(senders))

        def run(fn):
            barrier.wait()
            return fn()

        with ThreadPoolExecutor(max_workers=len(senders)) as pool:
            return list(pool.map(run, senders))

    def _track(self, sent: Sent) -> None:
        with self._lock:
            self.sent.append(sent)

    # --- waiting for the processor -------------------------------------------
    def _group(self) -> dict:
        return next(g for g in self.r_admin.xinfo_groups(STREAM) if g["name"] == GROUP)

    def _finished(self, sents: list[Sent]) -> set[str]:
        """Stream ids the processor has read AND acknowledged (it acks only after commit or dead-lettering)."""
        last = sid_tuple(self._group()["last-delivered-id"])
        ids = [s.stream_id for s in sents]
        lo, hi = min(ids, key=sid_tuple), max(ids, key=sid_tuple)
        unacked = {p["message_id"] for p in self.r_admin.xpending_range(STREAM, GROUP, min=lo, max=hi, count=100_000)}
        return {i for i in ids if sid_tuple(i) <= last and i not in unacked}

    def queue_state(self, sent: Sent) -> dict:
        """Where a message is: read by the processor yet? still unacked? pending hash? row in the database?"""
        delivered = sid_tuple(sent.stream_id) <= sid_tuple(self._group()["last-delivered-id"])
        unacked = bool(self.r_admin.xpending_range(STREAM, GROUP, min=sent.stream_id, max=sent.stream_id, count=1))
        status = self.r_admin.hget(pending_key(sent.request_key), "status") if sent.request_key else None
        in_db = bool(sent.request_key) and self.pg.execute(
            "SELECT 1 FROM fanfest.reservation_request WHERE request_key = %s::uuid",
            (sent.request_key,)).fetchone() is not None
        return {"delivered": delivered, "unacked": unacked, "pending_hash": status, "in_db": in_db}

    def wait(self, sents: list[Sent], timeout: float = 30.0) -> list[Result]:
        """Wait until the processor has finished every message, then return its result for each (same order)."""
        deadline = time.monotonic() + timeout
        want = {s.stream_id for s in sents}
        while True:
            done = self._finished(sents)
            if done >= want:
                break
            if time.monotonic() > deadline:
                raise AssertionError(f"processor did not finish within {timeout:.0f} s: {sorted(want - done)}")
            time.sleep(0.1)
        return self._results(sents)

    def book(self, attendee: str, event_code: str) -> Result:
        """Send one request and wait for it."""
        return self.wait([self.send_request(attendee, event_code)])[0]

    def processor_log(self) -> list[dict]:
        """Decision lines the processor logged since this test began, in processing order."""
        since = self.started.strftime("%Y-%m-%dT%H:%M:%SZ")
        p = docker("compose", "logs", "--no-color", "--no-log-prefix", "--since", since, "processor")
        if p.returncode != 0:
            raise RuntimeError(f"docker compose logs processor failed: {p.stderr.strip()}")
        lines = []
        for raw in p.stdout.splitlines():
            try:
                line = json.loads(raw)
            except ValueError:
                continue
            if isinstance(line, dict) and line.get("event") in ("request.decided", "request.dead_lettered"):
                lines.append(line)
        lines.sort(key=lambda line: line.get("ts", ""))   # stable: keeps log order within one millisecond
        return lines

    def _results(self, sents: list[Sent]) -> list[Result]:
        dlq = {f.get("stream_id"): (eid, f)
               for eid, f in self.r_admin.xrange(DLQ_STREAM, min=f"({self.dlq_start}", max="+")}
        want = {s.stream_id for s in sents}
        mine = {s.stream_id for s in self.sent}
        for _ in range(40):                    # the log can trail the ack by a moment
            # order = position among this test's messages, in the order the processor finished them
            lines = [line for line in self.processor_log() if line.get("stream_id") in mine]
            by_sid = {line["stream_id"]: (i, line) for i, line in enumerate(lines, start=1)}
            if want <= by_sid.keys():
                break
            time.sleep(0.25)
        else:
            raise AssertionError(f"no decision in the processor log for {sorted(want - by_sid.keys())}")

        results = []
        for s in sents:
            order, line = by_sid[s.stream_id]
            if s.stream_id in dlq:
                eid, entry = dlq[s.stream_id]
                results.append(Result(s, "dead_lettered", entry.get("error", ""), None, entry.get("detail"),
                                      order, line.get("ts"), eid, entry))
                continue
            res = Result(s, "decided", line.get("outcome", ""), line.get("request_id"), None, order, line.get("ts"))
            if s.kind == "request":
                rows = self.requests_for_key(s.request_key)
                assert rows, f"processor decided {s.request_key} but the database has no request row"
                db_id, db_outcome, db_detail = rows[0]
                # The log line and the database must agree (a repeat key gets the original answer).
                assert (db_id, db_outcome) == (res.request_id, res.outcome), (line, rows[0])
                res.detail = db_detail
            results.append(res)
        return results

    # --- reading the database --------------------------------------------------
    def seats(self, event_code: str) -> Seats:
        row = self.pg.execute(
            """SELECT e.capacity, e.reserved_count,
                      (SELECT count(*) FROM fanfest.reservation r WHERE r.event_id = e.event_id)
                 FROM fanfest.event e WHERE e.event_code = %s""", (event_code,)).fetchone()
        assert row, f"no event {event_code}"
        return Seats(event_code, row[0], row[1], row[2])

    def snapshot(self) -> dict:
        """Seat count of every event plus row totals: to prove that nothing changed."""
        seats = dict(self.pg.execute("SELECT event_code, reserved_count FROM fanfest.event ORDER BY 1").fetchall())
        res, req, canc = self.pg.execute(
            """SELECT (SELECT count(*) FROM fanfest.reservation),
                      (SELECT count(*) FROM fanfest.reservation_request),
                      (SELECT count(*) FROM fanfest.reservation_cancellation)""").fetchone()
        return {"seats": seats, "reservations": res, "requests": req, "cancellations": canc}

    def requests_for_key(self, key: str) -> list[tuple]:
        return self.pg.execute(
            """SELECT request_id, outcome::text, outcome_detail FROM fanfest.reservation_request
                WHERE request_key = %s::uuid""", (key,)).fetchall()

    def web_status(self, request_id: int) -> str | None:
        """Status the website shows for a decided request (view v_web_request)."""
        row = self.pg.execute("SELECT status FROM fanfest.v_web_request WHERE request_id = %s",
                              (request_id,)).fetchone()
        return row[0] if row else None

    def seats_held(self, attendee: str, event_code: str) -> int:
        return self.pg.execute(
            """SELECT count(*) FROM fanfest.reservation r
                 JOIN fanfest.attendee a USING (attendee_id) JOIN fanfest.event e USING (event_id)
                WHERE a.attendee_code = %s AND e.event_code = %s""", (attendee, event_code)).fetchone()[0]

    def cancellations(self, request_id: int) -> list[tuple]:
        """reservation_cancellation rows for one request: (cancellation_id, request_key)."""
        return self.pg.execute(
            """SELECT cancellation_id, request_key::text FROM fanfest.reservation_cancellation
                WHERE request_id = %s ORDER BY cancellation_id""", (request_id,)).fetchall()

    def pending_hash(self, key: str) -> dict:
        return self.r_admin.hgetall(pending_key(key))

    def max_request_id(self) -> int:
        return self.pg.execute("SELECT coalesce(max(request_id), 0) FROM fanfest.reservation_request").fetchone()[0]

    # --- containers ------------------------------------------------------------
    def compose(self, *args: str) -> None:
        print(f"  $ docker compose {' '.join(args)}")
        p = docker("compose", *args, timeout=90)
        if p.returncode != 0:
            raise RuntimeError(f"docker compose {' '.join(args)} failed: {p.stderr.strip()}")

    def processor_state(self) -> str:
        return docker("inspect", "-f", "{{.State.Status}}", "reservation_processor").stdout.strip()

    # --- clean-up ----------------------------------------------------------------
    def cleanup(self) -> None:
        # 1. Let anything still queued finish, so it isn't decided after its event is gone.
        if self.sent:
            deadline = time.monotonic() + 20
            want = {s.stream_id for s in self.sent}
            while time.monotonic() < deadline:
                try:
                    if self._finished(self.sent) >= want:
                        break
                except redis.RedisError:
                    break
                time.sleep(0.2)

        keys = sorted({s.request_key for s in self.sent if s.request_key})
        sids = [s.stream_id for s in self.sent]

        # 2. Database: the test's events, their requests, seats and cancellations.
        with self.pg.transaction():
            req_ids = [r[0] for r in self.pg.execute(
                """SELECT rr.request_id FROM fanfest.reservation_request rr
                    WHERE rr.event_id IN (SELECT event_id FROM fanfest.event WHERE event_code = ANY(%s))
                       OR rr.request_key = ANY(%s::uuid[])""", (self.events, keys)).fetchall()]
            n_canc = self.pg.execute("DELETE FROM fanfest.reservation_cancellation WHERE request_id = ANY(%s)",
                                     (req_ids,)).rowcount
            n_seat = self.pg.execute("DELETE FROM fanfest.reservation WHERE request_id = ANY(%s)",
                                     (req_ids,)).rowcount
            n_req = self.pg.execute("DELETE FROM fanfest.reservation_request WHERE request_id = ANY(%s)",
                                    (req_ids,)).rowcount
            n_evt = self.pg.execute("DELETE FROM fanfest.event WHERE event_code = ANY(%s)",
                                    (self.events,)).rowcount

        # 3. Redis: pending hashes and set members, the stream entries and dead letters of this test.
        dlq_ids = [eid for eid, f in self.r_admin.xrange(DLQ_STREAM, min=f"({self.dlq_start}", max="+")
                   if f.get("stream_id") in set(sids)]
        pipe = self.r_admin.pipeline(transaction=False)
        for s in self.sent:
            if s.request_key:
                pipe.delete(pending_key(s.request_key))
                if s.attendee_code:
                    pipe.srem(attendee_key(s.attendee_code), s.request_key)
        if sids:
            pipe.xdel(STREAM, *sids)
        if dlq_ids:
            pipe.xdel(DLQ_STREAM, *dlq_ids)
        pipe.execute()
        print(f"\n  cleanup: deleted {n_evt} test event(s), {n_req} request(s), {n_seat} seat(s), "
              f"{n_canc} cancellation(s); {len(sids)} stream entries, {len(dlq_ids)} dead letter(s)")


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------
@pytest.fixture(scope="session")
def pg():
    missing = [k for k in REQUIRED if not ENV.get(k)]
    if missing:
        pytest.exit(f"Missing {', '.join(missing)} (set them in .env)", returncode=2)
    conn = psycopg.connect(**pg_conninfo(ENV["DB_USER"], ENV["DB_PASSWORD"]), autocommit=True)
    yield conn
    conn.close()


@pytest.fixture
def pg_tx():
    """A superuser connection with autocommit off, for tests that open and fail their own transaction."""
    conn = psycopg.connect(**pg_conninfo(ENV["DB_USER"], ENV["DB_PASSWORD"]))
    yield conn
    conn.rollback()
    conn.close()


@pytest.fixture
def pg_as_processor():
    """Connected as fanfest_processor, the processor's own role: it may only run the two decision functions."""
    conn = psycopg.connect(**pg_conninfo("fanfest_processor", ENV["DB_PROCESSOR_PASSWORD"]))
    yield conn
    conn.rollback()
    conn.close()


@pytest.fixture(scope="session")
def r_web():
    client = redis_client("web", ENV["REDIS_WEB_PASSWORD"])
    yield client
    client.close()


@pytest.fixture(scope="session")
def r_admin():
    client = redis_client("admin", ENV["REDIS_ADMIN_PASSWORD"])
    yield client
    client.close()


def _state(pg, r_admin) -> dict:
    """Everything the tests may touch, to compare before and after the session."""
    s = {
        "events": pg.execute("SELECT event_code, capacity, reserved_count FROM fanfest.event ORDER BY 1").fetchall(),
        "redis stream entries": r_admin.xlen(STREAM),
        "redis dead letters": r_admin.xlen(DLQ_STREAM) if r_admin.exists(DLQ_STREAM) else "(no DLQ stream)",
        "redis pending hashes": sum(1 for _ in r_admin.scan_iter("fanfest:pending:*")),
        "redis attendee sets": sum(1 for _ in r_admin.scan_iter("fanfest:attendee:*")),
    }
    for table in ("attendee", "reservation", "reservation_request", "reservation_cancellation"):
        s[table] = pg.execute(f"SELECT count(*) FROM fanfest.{table}").fetchone()[0]
    return s


def _remove_leftovers(pg) -> None:
    """Delete test events and attendees left by an earlier run that was killed before its clean-up."""
    with pg.transaction():
        ids = [r[0] for r in pg.execute(
            """SELECT rr.request_id FROM fanfest.reservation_request rr
                WHERE rr.event_id IN (SELECT event_id FROM fanfest.event WHERE event_code LIKE %s)
                   OR rr.attendee_id IN (SELECT attendee_id FROM fanfest.attendee WHERE attendee_code = ANY(%s))""",
            (TEST_EVENT_PREFIX + "%", TEST_ATTENDEES)).fetchall()]
        pg.execute("DELETE FROM fanfest.reservation_cancellation WHERE request_id = ANY(%s)", (ids,))
        pg.execute("DELETE FROM fanfest.reservation WHERE request_id = ANY(%s)", (ids,))
        pg.execute("DELETE FROM fanfest.reservation_request WHERE request_id = ANY(%s)", (ids,))
        pg.execute("DELETE FROM fanfest.event WHERE event_code LIKE %s", (TEST_EVENT_PREFIX + "%",))
        pg.execute("DELETE FROM fanfest.attendee WHERE attendee_code = ANY(%s)", (TEST_ATTENDEES,))


@pytest.fixture(scope="session")
def attendees(pg, r_admin):
    """25 temporary attendees TST-9001..TST-9025, so no demo attendee's record is touched."""
    if not any(r_admin.scan_iter("fanfest:processor:heartbeat:*")):
        pytest.exit("The processor isn't running (no heartbeat in Redis). Start it: docker compose up -d",
                    returncode=2)
    _remove_leftovers(pg)
    before = _state(pg, r_admin)
    pg.execute(
        """INSERT INTO fanfest.attendee (attendee_code, first_name, last_name, email, is_test_fixture)
           SELECT code, 'M2', 'Tester ' || right(code, 4), 'm2.tester' || right(code, 4) || '@fanfest.example', true
             FROM unnest(%s::text[]) AS code""", (TEST_ATTENDEES,))
    yield list(TEST_ATTENDEES)

    _remove_leftovers(pg)
    if before["redis dead letters"] == "(no DLQ stream)" and r_admin.xlen(DLQ_STREAM) == 0:
        r_admin.delete(DLQ_STREAM)          # XDEL leaves an empty stream behind; it didn't exist before
    after = _state(pg, r_admin)
    changed = {k: (before[k], after[k]) for k in before if before[k] != after[k]}
    print("\n\nsession check: database and Redis compared with the start of the run")
    for k, v in after.items():
        if k != "events":
            print(f"  {k:<26} {v}")
    print(f"  {'events (code, capacity, reserved)':<26} {after['events']}")
    assert not changed, f"the tests left changes behind: {changed}"
    print("  unchanged: the demo data is as it was before the tests")


@pytest.fixture
def m2(request, pg, r_web, r_admin, attendees):
    helper = M2(request.node.name, pg, r_web, r_admin, attendees)
    yield helper
    helper.cleanup()
