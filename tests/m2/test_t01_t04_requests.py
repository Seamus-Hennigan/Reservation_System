"""
T01-T04: reservation requests through the real queue.

Each request is XADDed to fanfest:requests in the website's message format and
decided by the processor container (see conftest.py). Run with -s to see the
evidence each test prints: request ids, outcomes, and seat counts before and after.
"""
import psycopg
import pytest


def test_t01_concurrency(m2):
    m2.title("T01 concurrency: 22 overlapping requests from 22 different attendees for 5 seats")
    event = m2.new_event(capacity=5, label="T01")
    before = m2.seats(event)
    m2.show_seats("before", before)

    people = m2.attendees[:22]
    sent = m2.at_once(*[lambda a=a: m2.send_request(a, event) for a in people])
    print(f"  sent {len(sent)} requests at the same moment ({people[0]}..{people[-1]}, one thread each)")
    results = m2.wait(sent)
    m2.show(results, "every outcome, in processing order:")

    after = m2.seats(event)
    confirmed = [r for r in results if r.outcome == "ACCEPTED"]
    rejected = [r for r in results if r.outcome != "ACCEPTED"]
    print(f"  confirmed count: {len(confirmed)}   rejected: {len(rejected)}")
    print(f"  remaining capacity: {after.left} of {after.capacity}")
    m2.show_seats("after", after)

    assert len(results) == 22
    assert len(confirmed) == 5
    assert {r.outcome for r in rejected} == {"REJECTED_CAPACITY"}
    assert len({r.sent.attendee_code for r in confirmed}) == 5
    assert sorted(r.detail for r in confirmed) == [f"Seat {i} of 5" for i in range(1, 6)]
    assert after.reserved == after.rows == 5
    assert after.left == 0


def test_t02_same_request(m2):
    m2.title("T02 same request: one request_key sent twice")
    event = m2.new_event(capacity=5, label="T02")
    attendee = m2.attendees[0]
    key = m2.new_key()
    before = m2.seats(event)
    m2.show_seats("before", before)

    sent = m2.at_once(lambda: m2.send_request(attendee, event, key=key),
                      lambda: m2.send_request(attendee, event, key=key))
    print(f"  sent request_key {key} twice at the same moment "
          f"(stream ids {sent[0].stream_id} and {sent[1].stream_id})")
    print("  (the website's already_submitted() check is skipped on purpose: this shows the database holds anyway)")
    results = m2.wait(sent)
    m2.show(results, "outcomes:")

    after = m2.seats(event)
    rows = m2.requests_for_key(key)
    print(f"  reservation_request rows with this key: {len(rows)} -> {rows}")
    print(f"  seats held by {attendee} for this event: {m2.seats_held(attendee, event)}")
    m2.show_seats("after", after)

    assert len(rows) == 1
    assert [r.request_id for r in results] == [rows[0][0], rows[0][0]]
    assert [r.outcome for r in results] == ["ACCEPTED", "ACCEPTED"]
    assert m2.seats_held(attendee, event) == 1
    assert after.reserved == after.rows == before.reserved + 1


def test_t03_same_attendee(m2):
    m2.title("T03 same attendee: two different requests from one attendee for one event")
    event = m2.new_event(capacity=5, label="T03")
    attendee = m2.attendees[0]
    before = m2.seats(event)
    m2.show_seats("before", before)

    sent = m2.at_once(lambda: m2.send_request(attendee, event),
                      lambda: m2.send_request(attendee, event))
    print(f"  sent 2 requests with different request_keys from {attendee} at the same moment")
    results = m2.wait(sent)
    m2.show(results, "outcomes:")

    after = m2.seats(event)
    print(f"  seats held by {attendee} for this event: {m2.seats_held(attendee, event)}")
    m2.show_seats("after", after)

    assert sorted(r.outcome for r in results) == ["ACCEPTED", "REJECTED_DUPLICATE"]
    assert len({r.request_id for r in results}) == 2          # both were logged, as different requests
    assert m2.seats_held(attendee, event) == 1
    assert after.reserved == after.rows == before.reserved + 1


def test_t04_transaction_failure(m2, pg_as_processor, pg_tx):
    m2.title("T04 transaction failure: an error inside the reservation transaction changes nothing")
    event = m2.new_event(capacity=5, label="T04")
    attendee = m2.attendees[0]
    key = m2.new_key()
    before = m2.seats(event)
    m2.show_seats("before", before)

    # A) Bad input that fails after the lock, as the processor's own database role.
    print("  A) request_reservation() as fanfest_processor, with channel 'carrier-pigeon' and key " + key)
    print("     The function locks the event row (SELECT ... FOR UPDATE), decides ACCEPTED, and then its")
    print("     INSERT into reservation_request breaks the channel CHECK constraint.")
    with pytest.raises(psycopg.errors.CheckViolation) as err:
        with pg_as_processor.transaction():
            pg_as_processor.execute(
                "SELECT * FROM fanfest.request_reservation(%s, %s, %s, now(), %s::uuid)",
                (attendee, event, "carrier-pigeon", key))
    print(f"     error: SQLSTATE {err.value.sqlstate}: {str(err.value).splitlines()[0]}")
    after_a = m2.seats(event)
    m2.show_seats("after A", after_a)
    assert after_a == before
    assert m2.requests_for_key(key) == []

    # B) The seat is taken, then something fails before commit (SAVEPOINT).
    print("  B) In one transaction: SAVEPOINT, reserve a seat, then a forced error before commit")
    pg_tx.execute("SAVEPOINT before_reservation")
    req_id, outcome, detail = pg_tx.execute(
        "SELECT request_id, outcome::text, outcome_detail "
        "FROM fanfest.request_reservation(%s, %s, 'web', NULL, %s::uuid)", (attendee, event, key)).fetchone()
    count_sql = "SELECT reserved_count FROM fanfest.event WHERE event_code = %s"
    inside = pg_tx.execute(count_sql, (event,)).fetchone()[0]
    print(f"     inside the transaction: REQ-{req_id} {outcome} ({detail}), reserved_count = {inside}")
    with pytest.raises(psycopg.errors.DivisionByZero) as err:
        pg_tx.execute("SELECT 1/0 AS forced_failure")
    print(f"     forced error: SQLSTATE {err.value.sqlstate}: {str(err.value).splitlines()[0]}")
    pg_tx.execute("ROLLBACK TO SAVEPOINT before_reservation")
    back = pg_tx.execute(count_sql, (event,)).fetchone()[0]
    print(f"     after ROLLBACK TO SAVEPOINT: reserved_count = {back}; REQ-{req_id} no longer exists")
    pg_tx.commit()
    after_b = m2.seats(event)
    m2.show_seats("after B", after_b)
    assert outcome == "ACCEPTED" and inside == before.reserved + 1
    assert back == before.reserved
    assert after_b == before
    assert m2.requests_for_key(key) == []

    # C) The failed attempts left nothing behind: the same key through the queue works, once.
    print("  C) The same request_key through the queue now succeeds exactly once:")
    results = m2.wait([m2.send_request(attendee, event, key=key)])
    m2.show(results)
    after = m2.seats(event)
    m2.show_seats("after C", after)
    assert results[0].outcome == "ACCEPTED"
    assert after.reserved == after.rows == before.reserved + 1
