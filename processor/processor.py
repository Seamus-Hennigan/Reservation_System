"""
Campus Fan Fest reservation processor.

Reads request messages from the Redis stream `fanfest:requests` as a member of
the consumer group `processors`, re-validates each one against the message
contract (Milestone_1/03_message_contract.md), lets PostgreSQL decide it, and
acknowledges the message only after the database transaction has committed.

Delivery is at least once. A redelivered message is harmless because
`reservation_request.request_key` is UNIQUE and request_reservation() returns
the original outcome for a key it has already seen.

Every step writes one JSON object per line to stdout
(`docker compose logs processor`), and every request line carries request_key.
"""

import json
import os
import re
import signal
import socket
import sys
import time
from datetime import datetime, timedelta, timezone

import psycopg
import redis
from psycopg import errors as pg_errors

# --- Names from the message contract -------------------------------------
STREAM = "fanfest:requests"
DLQ_STREAM = "fanfest:requests:dlq"
GROUP = "processors"
PENDING_KEY = "fanfest:pending:{key}"
ATTENDEE_PENDING_KEY = "fanfest:attendee:{code}:pending"
HEARTBEAT_KEY = "fanfest:processor:heartbeat:{consumer}"

MAX_PAYLOAD_BYTES = 4096
MAX_DELIVERIES = 5
RECLAIM_IDLE_MS = 30_000
HEARTBEAT_TTL_S = 15
BLOCK_MS = 5_000
BATCH = 10

TYPE_REQUEST = "reservation.requested"
TYPE_CANCEL = "reservation.cancel_requested"
CHANNELS = {"web", "mobile", "kiosk", "load_test"}

UUID4_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
ATTENDEE_RE = re.compile(r"^(FAN|TST)-[0-9]{4}$")
EVENT_RE = re.compile(r"^[A-Z0-9-]{3,20}$")
BIGINT_MAX = 2**63 - 1

CONSUMER = os.getenv("PROCESSOR_NAME") or socket.gethostname()

_running = True


# --- Logging ---------------------------------------------------------------
def log(level: str, event: str, **fields) -> None:
    line = {
        "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
        "level": level,
        "component": "processor",
        "event": event,
        "consumer": CONSUMER,
    }
    line.update({k: v for k, v in fields.items() if v is not None})
    print(json.dumps(line, default=str, separators=(",", ":")), flush=True)


# --- Validation (TB3: never trust what came off the queue) -----------------
class InvalidMessage(Exception):
    def __init__(self, code: str, detail: str):
        super().__init__(detail)
        self.code = code
        self.detail = detail


def parse_time(value) -> datetime:
    if not isinstance(value, str):
        raise ValueError("not a string")
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError("no time zone")
    return dt


def validate(raw) -> dict:
    """Return a clean message dict, or raise InvalidMessage with a DLQ code."""
    if raw is None:
        raise InvalidMessage("invalid_payload", "missing payload field")
    if len(raw.encode("utf-8")) > MAX_PAYLOAD_BYTES:
        raise InvalidMessage("invalid_payload", "payload larger than 4 KiB")
    try:
        msg = json.loads(raw)
    except ValueError:
        raise InvalidMessage("invalid_payload", "payload is not JSON")
    if not isinstance(msg, dict):
        raise InvalidMessage("invalid_payload", "payload is not a JSON object")

    if msg.get("schema_version") != 1 or isinstance(msg.get("schema_version"), bool):
        raise InvalidMessage("unsupported_version", f"schema_version {msg.get('schema_version')!r}")

    mtype = msg.get("type")
    if mtype not in (TYPE_REQUEST, TYPE_CANCEL):
        raise InvalidMessage("unknown_type", f"type {mtype!r}")

    key = msg.get("request_key")
    if not isinstance(key, str) or not UUID4_RE.match(key):
        raise InvalidMessage("invalid_payload", "request_key is not a lower-case UUID v4")

    code = msg.get("attendee_code")
    if not isinstance(code, str) or not ATTENDEE_RE.match(code.strip().upper()):
        raise InvalidMessage("invalid_payload", "attendee_code has the wrong format")

    channel = msg.get("channel")
    if channel not in CHANNELS:
        raise InvalidMessage("invalid_payload", f"channel {channel!r}")

    try:
        submitted = parse_time(msg.get("submitted_at"))
    except ValueError:
        raise InvalidMessage("invalid_payload", "submitted_at is not an RFC 3339 time")
    if submitted > datetime.now(timezone.utc) + timedelta(minutes=5):
        raise InvalidMessage("invalid_payload", "submitted_at is more than 5 minutes in the future")

    if not isinstance(msg.get("producer"), str):
        raise InvalidMessage("invalid_payload", "producer missing")

    clean = {
        "type": mtype,
        "request_key": key,
        "attendee_code": code.strip().upper(),
        "channel": channel,
        "submitted_at": submitted,
    }

    if mtype == TYPE_REQUEST:
        event = msg.get("event_code")
        if not isinstance(event, str) or not EVENT_RE.match(event):
            raise InvalidMessage("invalid_payload", "event_code has the wrong format")
        clean["event_code"] = event
    else:
        target = msg.get("target_request_id")
        if isinstance(target, bool) or not isinstance(target, int) or not 1 <= target <= BIGINT_MAX:
            raise InvalidMessage("invalid_payload", "target_request_id is not a positive bigint")
        clean["target_request_id"] = target

    return clean


# --- Database --------------------------------------------------------------
def db_connect() -> psycopg.Connection:
    return psycopg.connect(
        host=os.getenv("DB_HOST", "db"),
        port=os.getenv("DB_PORT", "5432"),
        dbname=os.environ["DB_NAME"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASS"],
        application_name=f"fanfest-processor/{CONSUMER}"[:63],
        connect_timeout=5,
    )


def decide_request(conn, m: dict) -> dict:
    """One transaction: request_reservation() locks the event and decides."""
    with conn.transaction():
        row = conn.execute(
            "SELECT request_id, outcome::text, outcome_detail "
            "FROM fanfest.request_reservation(%s, %s, %s, %s, %s::uuid)",
            (m["attendee_code"], m["event_code"], m["channel"], m["submitted_at"], m["request_key"]),
        ).fetchone()
    return {"request_id": row[0], "outcome": row[1], "detail": row[2]}


def decide_cancel(conn, m: dict) -> dict:
    """
    One transaction: cancel_reservation_by_request() locks the event, checks the
    target request belongs to this attendee and still holds its seat, and
    releases exactly that seat. Every decision comes back as a row (CANCELLED,
    ALREADY_CANCELLED, REJECTED_NOT_OWNER, REJECTED_NOT_ACCEPTED); a redelivered
    message gets the same answer because request_key is UNIQUE.
    """
    with conn.transaction():
        row = conn.execute(
            "SELECT request_id, outcome, outcome_detail "
            "FROM fanfest.cancel_reservation_by_request(%s::bigint, %s, %s::uuid)",
            (m["target_request_id"], m["attendee_code"], m["request_key"]),
        ).fetchone()
    return {"request_id": row[0], "outcome": row[1], "detail": row[2]}


# --- Redis helpers -----------------------------------------------------------
def ensure_group(r: redis.Redis) -> None:
    try:
        # "0" rather than "$": anything queued before the first processor
        # started is still picked up (it can't have been processed yet).
        r.xgroup_create(STREAM, GROUP, id="0", mkstream=True)
        log("info", "group.created", stream=STREAM, group=GROUP)
    except redis.ResponseError as ex:
        if "BUSYGROUP" not in str(ex):
            raise


def delivery_count(r: redis.Redis, stream_id: str) -> int:
    info = r.xpending_range(STREAM, GROUP, min=stream_id, max=stream_id, count=1)
    return int(info[0]["times_delivered"]) if info else 1


def finish_ok(r: redis.Redis, stream_id: str, key: str, attendee: str | None) -> None:
    pipe = r.pipeline(transaction=False)
    pipe.xack(STREAM, GROUP, stream_id)
    pipe.delete(PENDING_KEY.format(key=key))
    if attendee:
        pipe.srem(ATTENDEE_PENDING_KEY.format(code=attendee), key)
    pipe.execute()


def dead_letter(r: redis.Redis, stream_id: str, raw, code: str, detail: str,
                key: str | None, attendee: str | None, deliveries: int) -> None:
    pipe = r.pipeline(transaction=False)
    pipe.xadd(DLQ_STREAM, {"payload": raw or "", "error": code, "detail": detail, "stream_id": stream_id})
    if key and UUID4_RE.match(key):
        pk = PENDING_KEY.format(key=key)
        # Only mark 'failed' if web created the hash; never invent one.
        if r.exists(pk):
            pipe.hset(pk, mapping={"status": "failed", "error": code})
    pipe.xack(STREAM, GROUP, stream_id)
    pipe.execute()
    log("warn", "request.dead_lettered", request_key=key, stream_id=stream_id,
        error=code, detail=detail, delivery_count=deliveries, attendee_code=attendee)


# --- Main loop ---------------------------------------------------------------
def handle(r: redis.Redis, conn_holder: dict, stream_id: str, fields: dict, deliveries: int) -> None:
    raw = fields.get("payload")
    started = time.monotonic()

    # Best-effort ids for logs even if the payload is bad.
    key = attendee = mtype = None
    try:
        loose = json.loads(raw) if raw else {}
        if isinstance(loose, dict):
            key = loose.get("request_key") if isinstance(loose.get("request_key"), str) else None
            attendee = loose.get("attendee_code") if isinstance(loose.get("attendee_code"), str) else None
            mtype = loose.get("type") if isinstance(loose.get("type"), str) else None
    except ValueError:
        pass
    if attendee:
        attendee = attendee.strip().upper()

    log("info", "request.consumed", request_key=key, type=mtype, stream_id=stream_id,
        delivery_count=deliveries)

    if deliveries > MAX_DELIVERIES:
        dead_letter(r, stream_id, raw, "max_deliveries", f"delivered {deliveries} times",
                    key, attendee, deliveries)
        return

    try:
        m = validate(raw)
    except InvalidMessage as ex:
        log("warn", "request.invalid", request_key=key, stream_id=stream_id, error=ex.code, detail=ex.detail)
        dead_letter(r, stream_id, raw, ex.code, ex.detail, key, attendee, deliveries)
        return

    try:
        if conn_holder.get("conn") is None or conn_holder["conn"].closed:
            conn_holder["conn"] = db_connect()
        conn = conn_holder["conn"]
        if m["type"] == TYPE_REQUEST:
            result = decide_request(conn, m)
        else:
            result = decide_cancel(conn, m)
    except pg_errors.NoDataFound as ex:  # P0002: unknown attendee, event or target request
        dead_letter(r, stream_id, raw, "unknown_reference", str(ex).strip(),
                    m["request_key"], m["attendee_code"], deliveries)
        return
    except psycopg.IntegrityError as ex:  # 23xxx
        dead_letter(r, stream_id, raw, "integrity_error", str(ex).strip(),
                    m["request_key"], m["attendee_code"], deliveries)
        return
    except (psycopg.OperationalError, pg_errors.SerializationFailure, pg_errors.QueryCanceled) as ex:
        # Not acked: XAUTOCLAIM hands it out again after 30 s.
        log("warn", "request.retry", request_key=m["request_key"], type=m["type"], stream_id=stream_id,
            delivery_count=deliveries, error=type(ex).__name__, detail=str(ex).strip())
        try:
            conn_holder["conn"].close()
        except Exception:
            pass
        conn_holder["conn"] = None
        return
    except Exception as ex:
        log("error", "request.retry", request_key=m["request_key"], type=m["type"], stream_id=stream_id,
            delivery_count=deliveries, error=type(ex).__name__, detail=str(ex).strip())
        try:
            conn_holder["conn"].close()
        except Exception:
            pass
        conn_holder["conn"] = None
        return

    log("info", "request.decided", request_key=m["request_key"], type=m["type"], stream_id=stream_id,
        request_id=result["request_id"], outcome=result["outcome"],
        attendee_code=m["attendee_code"], event_code=m.get("event_code"),
        duration_ms=int((time.monotonic() - started) * 1000))

    # Committed: now (and only now) acknowledge and clear the pending status.
    finish_ok(r, stream_id, m["request_key"], m["attendee_code"])
    log("info", "request.acked", request_key=m["request_key"], stream_id=stream_id)


def stop(*_):
    global _running
    _running = False


def main() -> int:
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    r = redis.Redis(
        host=os.getenv("REDIS_HOST", "redis"),
        port=int(os.getenv("REDIS_PORT", "6379")),
        username=os.getenv("REDIS_USER") or None,      # ACL user 'processor' (docker-compose.yml)
        password=os.getenv("REDIS_PASSWORD") or None,
        decode_responses=True,
        socket_timeout=BLOCK_MS / 1000 + 5,
        socket_connect_timeout=5,
    )
    conn_holder = {"conn": None}
    log("info", "processor.started", stream=STREAM, group=GROUP)

    group_ready = False
    while _running:
        try:
            if not group_ready:
                ensure_group(r)
                group_ready = True
            r.set(HEARTBEAT_KEY.format(consumer=CONSUMER), datetime.now(timezone.utc).isoformat(),
                  ex=HEARTBEAT_TTL_S)

            # 1) Take over entries another consumer left unacked for > 30 s.
            _, claimed, _ = r.xautoclaim(STREAM, GROUP, CONSUMER, min_idle_time=RECLAIM_IDLE_MS,
                                         start_id="0-0", count=BATCH)
            for stream_id, fields in claimed:
                if fields is None:  # entry was trimmed from the stream
                    r.xack(STREAM, GROUP, stream_id)
                    continue
                handle(r, conn_holder, stream_id, fields, delivery_count(r, stream_id))

            # 2) New entries.
            resp = r.xreadgroup(GROUP, CONSUMER, {STREAM: ">"}, count=BATCH, block=BLOCK_MS)
            for _, entries in resp or []:
                for stream_id, fields in entries:
                    handle(r, conn_holder, stream_id, fields, 1)
        except redis.ConnectionError as ex:
            log("error", "redis.unavailable", detail=str(ex))
            group_ready = False
            time.sleep(2)
        except redis.ResponseError as ex:
            if "NOGROUP" in str(ex):  # stream or group was deleted (e.g. FLUSHALL)
                group_ready = False
                continue
            log("error", "redis.error", detail=str(ex))
            time.sleep(2)

    if conn_holder.get("conn") is not None:
        conn_holder["conn"].close()
    try:
        r.delete(HEARTBEAT_KEY.format(consumer=CONSUMER))
    except redis.RedisError:
        pass
    log("info", "processor.stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
