"""
T10-T14: cancellations through the real queue.

A cancel is a reservation.cancel_requested message naming the request whose seat
it gives back (target_request_id), in the website's format (see conftest.py).
The website only offers Cancel for your own confirmed seat; these tests also send
cancels it would never send, the way a stale page or a crafted message could.
Run with -s to see the evidence.
"""
import psycopg
import pytest


def test_t10_cancel(m2):
    m2.title("T10 cancel: cancel one confirmed reservation")
    event = m2.new_event(capacity=5, label="T10")
    attendee = m2.attendees[0]
    booked = m2.book(attendee, event)
    m2.show([booked], "booked:")
    before = m2.seats(event)
    m2.show_seats("before", before)
    print(f"  website status of {booked.req}: {m2.web_status(booked.request_id)}")

    cancel = m2.wait([m2.send_cancel(attendee, booked.request_id)])[0]
    m2.show([cancel], "cancel:")
    after = m2.seats(event)
    status = m2.web_status(booked.request_id)
    rows = m2.cancellations(booked.request_id)
    print(f"  website status of {booked.req}: {status}")
    print(f"  reservation_cancellation rows for {booked.req}: {rows}")
    m2.show_seats("after", after)

    assert booked.outcome == "ACCEPTED"
    assert cancel.outcome == "CANCELLED" and cancel.request_id == booked.request_id
    assert status == "cancelled"
    assert rows == [(rows[0][0], cancel.sent.request_key)]
    assert after.reserved == after.rows == before.reserved - 1


def test_t11_repeat_cancel(m2):
    m2.title("T11 repeat cancel: repeated and overlapping cancels of one reservation")
    event = m2.new_event(capacity=5, label="T11")
    attendee, other = m2.attendees[:2]
    booked = m2.book(attendee, event)
    bystander = m2.book(other, event)
    m2.show([booked, bystander], "booked:")
    before = m2.seats(event)
    m2.show_seats("before", before)

    target = booked.request_id
    key = m2.new_key()
    sent = m2.at_once(lambda: m2.send_cancel(attendee, target, key=key),     # the same cancel twice...
                      lambda: m2.send_cancel(attendee, target, key=key),
                      lambda: m2.send_cancel(attendee, target),              # ...and two more with new keys
                      lambda: m2.send_cancel(attendee, target))
    print(f"  sent 4 cancels of {booked.req} at the same moment: key {key} twice, plus 2 with their own keys")
    results = m2.wait(sent)
    late = m2.wait([m2.resend(sent[0])])
    print("  then sent the first one again after all of them were done")
    m2.show(results + late, "outcomes, in processing order:")

    after = m2.seats(event)
    rows = m2.cancellations(target)
    print(f"  reservation_cancellation rows for {booked.req}: {rows}")
    print(f"  website status: {booked.req} {m2.web_status(target)}, "
          f"{bystander.req} ({other}) {m2.web_status(bystander.request_id)}")
    m2.show_seats("after", after)

    everything = results + late
    assert len(rows) == 1                                           # the seat was released once
    winner = rows[0][1]
    assert {r.outcome for r in everything} <= {"CANCELLED", "ALREADY_CANCELLED"}
    # CANCELLED only ever comes back for the key that released the seat
    # (again for its own repeats); every other cancel gets ALREADY_CANCELLED.
    assert {r.sent.request_key for r in everything if r.outcome == "CANCELLED"} == {winner}
    assert m2.web_status(target) == "cancelled"
    assert m2.web_status(bystander.request_id) == "confirmed"
    assert after.reserved == after.rows == before.reserved - 1


def _full_event_race(m2, label, order):
    """Fill a 3-seat event, then send a cancel and a new request together in the given order."""
    event = m2.new_event(capacity=3, label=label)
    holders, newcomer = m2.attendees[:3], m2.attendees[3]
    booked = [m2.book(h, event) for h in holders]
    assert [b.outcome for b in booked] == ["ACCEPTED"] * 3
    full = m2.seats(event)
    print(f"\n  [{label}] {order}")
    m2.show_seats("full", full)

    cancel = lambda: m2.send_cancel(holders[0], booked[0].request_id)
    request = lambda: m2.send_request(newcomer, event)
    if order == "request queued first":
        sent = [request(), cancel()]
    elif order == "cancel queued first":
        sent = list(reversed([cancel(), request()]))
    else:                                                          # both at the same moment
        sent = m2.at_once(request, cancel)
    results = m2.wait(sent)
    req_result, cancel_result = results

    print("  processing order (processor log time):")
    for i, r in enumerate(sorted(results, key=lambda r: r.order), start=1):
        what = (f"cancel of {booked[0].req} by {holders[0]}" if r.sent.kind == "cancel"
                else f"request by {newcomer}")
        print(f"    {i}. {r.decided_at}  {what:<34} -> {r.outcome} {r.req}  stream={r.sent.stream_id}")
    after = m2.seats(event)
    m2.show_seats("after", after)

    assert after.reserved <= after.capacity, "oversold"
    assert after.reserved == after.rows
    assert cancel_result.outcome == "CANCELLED"
    if cancel_result.order < req_result.order:     # the seat was free again when the request was decided
        assert req_result.outcome == "ACCEPTED" and after.reserved == 3
    else:                                          # still full when the request was decided
        assert req_result.outcome == "REJECTED_CAPACITY" and after.reserved == 2
    return cancel_result.order < req_result.order


def test_t12_cancel_on_full(m2):
    m2.title("T12 cancel on a full event while another attendee requests a seat")
    cancel_won = [_full_event_race(m2, "T12A", "request queued first"),
                  _full_event_race(m2, "T12B", "cancel queued first"),
                  _full_event_race(m2, "T12C", "both at the same moment")]
    # With the requests queued in a fixed order, both possible orders were really exercised.
    assert cancel_won[:2] == [False, True]


def test_t13_bad_cancel(m2):
    m2.title("T13 bad cancel: an unknown request, a rejected request, and someone else's seat")
    event = m2.new_event(capacity=1, label="T13")
    holder, loser = m2.attendees[:2]
    seat = m2.book(holder, event)
    rejected = m2.book(loser, event)
    m2.show([seat, rejected], "setup:")
    before = m2.seats(event)
    snap_before = m2.snapshot()
    m2.show_seats("before", before)

    unknown = m2.max_request_id() + 1_000_000
    sent = [m2.send_cancel(holder, unknown),                    # no such request
            m2.send_cancel(loser, rejected.request_id),         # rejected, so it holds no seat
            m2.send_cancel(loser, seat.request_id)]             # the holder's seat, cancelled by someone else
    print(f"  sent: cancel REQ-{unknown} (doesn't exist), cancel {rejected.req} (rejected), "
          f"{loser} cancels {holder}'s {seat.req}")
    results = m2.wait(sent)
    m2.show(results, "outcomes:")
    m2.show_dlq(results[0])

    after = m2.seats(event)
    m2.show_seats("after", after)
    print(f"  website status of {seat.req}: {m2.web_status(seat.request_id)}; "
          f"cancellation rows: {m2.cancellations(seat.request_id) + m2.cancellations(rejected.request_id)}")

    assert seat.outcome == "ACCEPTED" and rejected.outcome == "REJECTED_CAPACITY"
    assert results[0].state == "dead_lettered" and results[0].outcome == "unknown_reference"
    assert results[1].outcome == "REJECTED_NOT_ACCEPTED"
    assert results[2].outcome == "REJECTED_NOT_OWNER"
    assert after == before                                       # no capacity came back
    assert m2.web_status(seat.request_id) == "confirmed"
    assert m2.cancellations(seat.request_id) == [] and m2.cancellations(rejected.request_id) == []
    assert m2.snapshot() == snap_before


def test_t14_cancel_failure(m2, pg_tx):
    m2.title("T14 cancel failure: a cancel fails part-way, then is retried")
    event = m2.new_event(capacity=5, label="T14")
    attendee = m2.attendees[0]
    booked = m2.book(attendee, event)
    m2.show([booked], "booked:")
    before = m2.seats(event)
    m2.show_seats("before", before)
    key = m2.new_key()

    # A) The seat is released inside the transaction, then the transaction fails.
    print(f"  A) cancel_reservation_by_request({booked.request_id}, {attendee}, {key}) in a transaction,")
    print("     then a forced error before commit")
    outcome = pg_tx.execute(
        "SELECT outcome FROM fanfest.cancel_reservation_by_request(%s, %s, %s::uuid)",
        (booked.request_id, attendee, key)).fetchone()[0]
    inside = pg_tx.execute("SELECT reserved_count FROM fanfest.event WHERE event_code = %s", (event,)).fetchone()[0]
    print(f"     inside the transaction: {outcome}, reserved_count = {inside}")
    with pytest.raises(psycopg.errors.DivisionByZero) as err:
        pg_tx.execute("SELECT 1/0 AS forced_failure")
    print(f"     forced error: SQLSTATE {err.value.sqlstate}: {str(err.value).splitlines()[0]}")
    pg_tx.rollback()
    after_a = m2.seats(event)
    m2.show_seats("after A", after_a)
    print(f"     website status of {booked.req}: {m2.web_status(booked.request_id)}; "
          f"cancellation rows: {m2.cancellations(booked.request_id)}")
    assert outcome == "CANCELLED" and inside == before.reserved - 1
    assert after_a == before
    assert m2.web_status(booked.request_id) == "confirmed"
    assert m2.cancellations(booked.request_id) == []

    # B) Retry: the same cancel (same request_key) through the queue.
    print("  B) retry through the queue with the same request_key:")
    retry = m2.wait([m2.send_cancel(attendee, booked.request_id, key=key)])[0]
    m2.show([retry])
    after_b = m2.seats(event)
    m2.show_seats("after B", after_b)
    assert retry.outcome == "CANCELLED"
    assert after_b.reserved == after_b.rows == before.reserved - 1

    # C) The retry is delivered once more: same answer, no second seat back.
    print("  C) the same message delivered again:")
    again = m2.wait([m2.resend(retry.sent)])[0]
    m2.show([again])
    after = m2.seats(event)
    rows = m2.cancellations(booked.request_id)
    print(f"     reservation_cancellation rows for {booked.req}: {rows}")
    m2.show_seats("after C", after)
    print(f"  seats given back in total: {before.reserved - after.reserved}")
    assert again.outcome == "CANCELLED"
    assert rows == [(rows[0][0], key)]
    assert after == after_b
    assert before.reserved - after.reserved == 1
