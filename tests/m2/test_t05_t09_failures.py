"""
T05-T09: bad requests, a stopped processor, and redelivery.

Messages go onto the real queue (see conftest.py). T08 stops and starts the
processor container with docker compose. Run with -s to see the evidence.
"""
import json
import time
from datetime import datetime, timedelta, timezone


def test_t05_unknown_event(m2):
    m2.title("T05 unknown event: a request for an event code that doesn't exist")
    code = "NO-SUCH-EVENT"                         # right format, but no such event
    assert not m2.event_exists(code)
    before = m2.snapshot()
    m2.show_snapshot("before", before)

    result = m2.wait([m2.send_request(m2.attendees[0], code)])[0]
    m2.show([result], "result:")
    m2.show_dlq(result)
    print(f"  pending hash the status page reads: {m2.pending_hash(result.sent.request_key)}")

    after = m2.snapshot()
    m2.show_snapshot("after", after)
    assert result.state == "dead_lettered"
    assert result.outcome == "unknown_reference"
    assert "Unknown event code NO-SUCH-EVENT" in result.detail
    assert m2.requests_for_key(result.sent.request_key) == []
    assert after == before


def test_t06_unknown_attendee(m2):
    m2.title("T06 unknown attendee: a request from an attendee code that doesn't exist")
    event = m2.new_event(capacity=5, label="T06")
    code = "TST-8999"                              # right format, but no such attendee
    assert not m2.attendee_exists(code)
    before = m2.snapshot()
    m2.show_snapshot("before", before)
    m2.show_seats("before", m2.seats(event))

    result = m2.wait([m2.send_request(code, event)])[0]
    m2.show([result], "result:")
    m2.show_dlq(result)
    print(f"  pending hash the status page reads: {m2.pending_hash(result.sent.request_key)}")

    after = m2.snapshot()
    m2.show_seats("after", m2.seats(event))
    m2.show_snapshot("after", after)
    assert result.state == "dead_lettered"
    assert result.outcome == "unknown_reference"
    assert "Unknown attendee code TST-8999" in result.detail
    assert m2.requests_for_key(result.sent.request_key) == []
    assert after == before


def test_t07_malformed(m2):
    m2.title("T07 malformed messages: each one breaks the message contract in one way")
    event = m2.new_event(capacity=5, label="T07")
    attendee = m2.attendees[0]

    def payload(**changes):
        msg = m2.request_message(attendee, event)
        for k, v in changes.items():
            if v is None:
                msg.pop(k, None)
            else:
                msg[k] = v
        return {"payload": json.dumps(msg, separators=(",", ":"))}

    future = (datetime.now(timezone.utc) + timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    cancel = m2.cancel_message(attendee, 1)
    cancel["target_request_id"] = "REQ-1"
    cases = [
        ("not JSON",                     {"payload": "this is not json"},             "invalid_payload"),
        ("JSON, but not an object",      {"payload": "[1, 2, 3]"},                    "invalid_payload"),
        ("no payload field",             {"data": payload()["payload"]},              "invalid_payload"),
        ("schema_version 2",             payload(schema_version=2),                   "unsupported_version"),
        ("unknown type",                 payload(type="reservation.upgrade_requested"), "unknown_type"),
        ("request_key not a UUID v4",    payload(request_key="not-a-uuid"),           "invalid_payload"),
        ("attendee_code wrong format",   payload(attendee_code="FAN-1"),              "invalid_payload"),
        ("event_code missing",           payload(event_code=None),                    "invalid_payload"),
        ("channel not allowed",          payload(channel="carrier-pigeon"),           "invalid_payload"),
        ("submitted_at a day ahead",     payload(submitted_at=future),                "invalid_payload"),
        ("payload over 4 KiB",           payload(padding="x" * 5000),                 "invalid_payload"),
        ("cancel, target id is text",    {"payload": json.dumps(cancel, separators=(",", ":"))}, "invalid_payload"),
    ]

    before = m2.snapshot()
    m2.show_snapshot("before", before)
    m2.show_seats("before", m2.seats(event))
    sent = [m2.send_raw(fields, label) for label, fields, _ in cases]
    results = m2.wait(sent)

    print(f"  {'case':<28} {'DLQ entry':<17} {'error':<20} detail")
    for (label, _, expected), r in zip(cases, results):
        print(f"  {label:<28} {r.dlq_id or '(none)':<17} {r.outcome:<20} {r.detail}")

    after = m2.snapshot()
    m2.show_seats("after", m2.seats(event))
    m2.show_snapshot("after", after)
    for (label, _, expected), r in zip(cases, results):
        assert r.state == "dead_lettered", label
        assert r.outcome == expected, label
    assert after == before


def test_t08_processor_stopped(m2):
    m2.title("T08 processor stopped: requests wait in the queue, then are decided after a restart")
    event = m2.new_event(capacity=5, label="T08")
    before = m2.seats(event)
    m2.show_seats("before", before)

    m2.compose("stop", "processor")
    try:
        print(f"  processor container: {m2.processor_state()}")
        sent = [m2.send_request(a, event) for a in m2.attendees[:3]]
        print(f"  queued {len(sent)} requests; waiting 3 s with the processor stopped")
        time.sleep(3)
        for s in sent:
            st = m2.queue_state(s)
            print(f"    {s.attendee_code} key={s.request_key} stream={s.stream_id}: "
                  f"read by processor={st['delivered']}, pending hash status={st['pending_hash']!r}, "
                  f"row in database={st['in_db']}")
            assert not st["delivered"]
            assert st["pending_hash"] == "pending"
            assert not st["in_db"]
        stopped = m2.seats(event)
        m2.show_seats("stopped", stopped)
        assert stopped == before
    finally:
        m2.compose("start", "processor")
    print(f"  processor container: {m2.processor_state()}")

    results = m2.wait(sent, timeout=60)
    m2.show(results, "after the restart:")
    after = m2.seats(event)
    m2.show_seats("after", after)
    for s in sent:
        st = m2.queue_state(s)
        print(f"    {s.attendee_code}: pending hash status={st['pending_hash']!r}, row in database={st['in_db']}")
        assert st["pending_hash"] is None and st["in_db"]
    assert [r.outcome for r in results] == ["ACCEPTED"] * 3
    assert after.reserved == after.rows == before.reserved + 3


def test_t09_redelivery(m2):
    m2.title("T09 redelivery: a message whose request_key was already processed comes again")
    event = m2.new_event(capacity=5, label="T09")
    attendee = m2.attendees[0]
    before = m2.seats(event)
    m2.show_seats("before", before)

    first = m2.book(attendee, event)
    m2.show([first], "first delivery:")
    middle = m2.seats(event)
    m2.show_seats("between", middle)

    again = m2.wait([m2.resend(first.sent)])[0]
    m2.show([again], "same payload again (what XAUTOCLAIM redelivery looks like to the processor):")
    after = m2.seats(event)
    rows = m2.requests_for_key(first.sent.request_key)
    print(f"  reservation_request rows with this key: {len(rows)} -> {rows}")
    m2.show_seats("after", after)

    assert first.outcome == "ACCEPTED"
    assert (again.request_id, again.outcome) == (first.request_id, first.outcome)
    assert len(rows) == 1
    assert middle.reserved == before.reserved + 1
    assert after == middle
