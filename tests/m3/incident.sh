#!/usr/bin/env bash
# Milestone 3 incident "Ric Flair": the processor dies AFTER the database commit
# but BEFORE XACK. See Milestone_3/04_incident_ric_flair.md.
#
# A plain `docker kill` right after the commit is a race: the gap between COMMIT
# and XACK is well under a millisecond. To land the crash in that gap every
# time, the script controls both sides and changes no code or configuration:
#   1. It holds the event's row lock in PostgreSQL (SELECT ... FOR UPDATE), so the
#      processor waits inside request_reservation() after it has read the message.
#   2. It runs CLIENT PAUSE 30000 WRITE on Redis. Redis still accepts connections
#      but holds every write command (XACK, DEL, SREM) without running it.
#   3. It releases the lock. The processor COMMITs in PostgreSQL, logs
#      request.decided, sends XACK, and then blocks there.
#   4. docker kill reservation_processor (SIGKILL) = the crash.
#   5. CLIENT UNPAUSE. The killed client's XACK never runs: the message is
#      still in the consumer group's pending list, and the pending hash is still there.
#   6. The processor is started again. After 30 s idle, XAUTOCLAIM reclaims the
#      message (delivery 2). request_reservation() finds the same request_key and
#      returns the original decision, so no second seat is taken.
#
# Run from the project folder, with the system up:  bash tests/m3/incident.sh
# It takes about 45 s. Website writes pause for a few seconds during step 2-5.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

M3_SIDS=$(mktemp); export M3_SIDS
TL=$(mktemp)
FAILS=0
START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
mark() { printf '%s|%s|%s\n' "$(ts)" "$1" "$2" >> "$TL"; say "$1  $2"; }

finish() {
    r_admin CLIENT UNPAUSE >/dev/null 2>&1
    [[ "$(docker inspect -f '{{.State.Running}}' reservation_processor)" == true ]] || docker start reservation_processor >/dev/null 2>&1
    cleanup_m3
    rm -f "$M3_SIDS" "$TL"
}
trap finish EXIT

plog() {   # processor log lines for this run's key, one event
    docker logs reservation_processor --since "$START" 2>&1 | grep "\"request_key\":\"$KEY\"" | grep "\"event\":\"$1\""
}
wait_log() {  # event seconds [extra grep]
    local i
    for ((i = 0; i < $2; i++)); do
        if [[ -n "${3:-}" ]]; then plog "$1" | grep -q "$3" && return 0
        else [[ -n "$(plog "$1")" ]] && return 0; fi
        sleep 1
    done
    return 1
}

hr; echo "Milestone 3 incident: processor stops after COMMIT, before XACK   $(ts)"; hr
cleanup_m3
wait_processor || { echo "processor isn't running its loop"; exit 1; }
make_attendee TST-9102
EVT=$(make_event INC 5)
KEY=$(new_key)
echo "Test event $EVT (capacity 5), attendee TST-9102, request_key $KEY"

# 1. hold the event lock so the processor waits inside its transaction
docker exec reservation_db psql -X -U "$DB_USER" -d "$DB_NAME" -tA -c \
  "BEGIN; SELECT event_id FROM fanfest.event WHERE event_code = '$EVT' FOR UPDATE; SELECT pg_sleep(6); COMMIT;" >/dev/null 2>&1 &
LOCKPID=$!
sleep 1.5
mark "db       " "test lock taken on event $EVT (holds 6 s)"

# 2. the website's part (same commands as enqueue() in data.php, as Redis user web)
SID=$(send_request TST-9102 "$EVT" "$KEY")
mark "web      " "XADD $STREAM id=$SID, HSET fanfest:pending:$KEY status=pending"

wait_log request.consumed 10 || { echo "FAIL: processor didn't consume the message"; exit 1; }
mark "processor" "request.consumed (delivery 1), now waiting for the event lock"
W=$(pg "SELECT wait_event_type || '/' || wait_event FROM pg_stat_activity WHERE application_name LIKE 'fanfest-processor%' AND state = 'active'")
mark "db       " "processor session is waiting: ${W:-?}"

# 3. freeze Redis writes
r_admin CLIENT PAUSE 30000 WRITE >/dev/null
mark "redis    " "CLIENT PAUSE 30000 WRITE (XACK/DEL/SREM will be held)"

wait "$LOCKPID"
mark "db       " "test lock released"
wait_log request.decided 10 || { echo "FAIL: processor didn't decide"; exit 1; }
DEC=$(decision "$KEY")
RID=${DEC%%|*}
mark "processor" "request.decided REQ-$RID ${DEC##*|} (COMMIT done), XACK now blocked"
mark "db       " "row committed: $(pg "SELECT 'REQ-' || rr.request_id || ' ' || rr.outcome || ' requested_at=' || rr.requested_at || ' seat reserved_at=' || coalesce(r.reserved_at::text, '-') FROM fanfest.reservation_request rr LEFT JOIN fanfest.reservation r USING (request_id) WHERE rr.request_key = '$KEY'")"

# 4. crash
docker kill reservation_processor >/dev/null
mark "processor" "docker kill reservation_processor (SIGKILL) before XACK ran"
sleep 2

# 5. unpause and look at the state the crash left
r_admin CLIENT UNPAUSE >/dev/null
mark "redis    " "CLIENT UNPAUSE"
sleep 1
PEND=$(r_admin XPENDING "$STREAM" "$GROUP" - + 100 | paste - - - - | grep "^$SID" || true)
HASH=$(r_admin HGET "fanfest:pending:$KEY" status)
if [[ -n "$PEND" ]]; then
    mark "redis    " "message still unacked: $(echo "$PEND" | awk '{print "id="$1" consumer="$2" idle_ms="$3" deliveries="$4}')"
else
    echo "  FAIL: the message is no longer pending, so the crash didn't land between COMMIT and XACK"; FAILS=$((FAILS + 1))
fi
mark "redis    " "pending hash status = ${HASH:-(gone)}  (status page still shows the DB result: it reads PostgreSQL first)"
echo "  state now: seats $(pg "SELECT reserved_count || '/' || capacity FROM fanfest.event WHERE event_code = '$EVT'"), rows for the key: $(pg "SELECT count(*) FROM fanfest.reservation_request WHERE request_key = '$KEY'")"

# 6. recover
[[ "$(docker inspect -f '{{.State.Running}}' reservation_processor)" == true ]] || docker start reservation_processor >/dev/null
mark "processor" "container running again ($(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}}' reservation_processor)); XAUTOCLAIM takes entries idle > 30 s"
# only request.consumed carries delivery_count; the second request.decided line is the redelivery
if wait_log request.consumed 60 '"delivery_count":2' && \
   for ((i = 0; i < 10; i++)); do (( $(plog request.decided | wc -l) >= 2 )) && break; sleep 1; done && \
   (( $(plog request.decided | wc -l) >= 2 )); then
    L=$(plog request.consumed | grep '"delivery_count":2' | head -1)
    mark "processor" "request.consumed (delivery 2, reclaimed by XAUTOCLAIM) at $(echo "$L" | jq -r .ts)"
    L=$(plog request.decided | tail -1)
    mark "processor" "request.decided again: REQ-$(echo "$L" | jq -r .request_id) $(echo "$L" | jq -r .outcome) at $(echo "$L" | jq -r .ts)"
    wait_log request.acked 10 && mark "processor" "request.acked at $(plog request.acked | tail -1 | jq -r .ts)"
else
    echo "  FAIL: the message wasn't reclaimed within 60 s"; FAILS=$((FAILS + 1))
fi

# 7. verify: no double booking
hr; echo "Checks"
N_REQ=$(pg "SELECT count(*) FROM fanfest.reservation_request WHERE request_key = '$KEY'")
N_SEAT=$(pg "SELECT count(*) FROM fanfest.reservation r JOIN fanfest.event e USING (event_id) WHERE e.event_code = '$EVT'")
CNT=$(pg "SELECT reserved_count FROM fanfest.event WHERE event_code = '$EVT'")
PEND2=$(r_admin XPENDING "$STREAM" "$GROUP" - + 100 | paste - - - - | grep -c "^$SID" || true)
HASH2=$(r_admin EXISTS "fanfest:pending:$KEY")
REDEC=$( (( $(plog request.decided | wc -l) >= 2 )) && plog request.decided | tail -1 | jq -r .request_id || echo "(no redelivery)")
chk() { if [[ "$2" == "$3" ]]; then echo "  PASS  $1 = $2"; else echo "  FAIL  $1 = $2 (expected $3)"; FAILS=$((FAILS + 1)); fi; }
chk "reservation_request rows for the request_key" "$N_REQ" 1
chk "seats for the event (reservation rows)" "$N_SEAT" 1
chk "event.reserved_count" "$CNT" 1
chk "request_id on redelivery (same as first)" "$REDEC" "$RID"
chk "message still pending in the group" "$PEND2" 0
chk "pending hash still in Redis" "$HASH2" 0

hr; echo "Timeline (UTC; the processor's own log timestamps are in the lines above)"
sort "$TL" | awk -F'|' '{printf "  %s  %s  %s\n", $1, $2, $3}'
hr
if ((FAILS == 0)); then echo "RESULT: PASS. Crash between COMMIT and XACK: the message was reclaimed, and request_key prevented a double booking."
else echo "RESULT: FAIL ($FAILS check(s) failed)"; fi
exit $((FAILS > 0))
