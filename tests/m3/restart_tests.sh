#!/usr/bin/env bash
# Milestone 3: restart test.
#
# 1. Makes one confirmed reservation through the real path: a request goes onto
#    the Redis stream the way the website sends it, and the processor container
#    confirms it in PostgreSQL.
# 2. Leaves one message pending (delivered but not acknowledged) on a separate
#    probe stream, fanfest:m3:probe, with consumer group m3probe. This is the same
#    state a request is in when the processor has read it but not acked it yet.
#    The real queue isn't touched, so the real processor can't take it.
# 3. Restarts web, processor, db and redis one at a time with
#    `docker compose restart <service>`. After each restart it prints whether the
#    confirmed record and the pending message survived.
# 4. Sends one more request to show that the system works after all four restarts.
#
# Redis persistence settings (docker-compose.yml, redis service):
#   --appendonly yes        every write is logged to the AOF in /data (./redis_data)
#   --appendfsync everysec  the AOF is fsynced once a second. A clean stop
#                           (docker compose restart sends SIGTERM) flushes everything.
#                           A crash or power loss can lose up to about 1 s of writes.
#   RDB snapshots keep the redis:7 defaults; the AOF is what is loaded on start.
#   ./redis_data:/data      the AOF lives on the host, so it outlives the container.
# PostgreSQL: WAL with an fsync on every commit, in ./db_data.
#
# Run from the project folder, with the system up:  bash tests/m3/restart_tests.sh
# Exit code 0 = every check passed.

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

M3_SIDS=$(mktemp); export M3_SIDS
PROBE=fanfest:m3:probe
PROBE_GROUP=m3probe
FAILS=0

finish() {
    r_admin DEL "$PROBE" >/dev/null 2>&1
    cleanup_m3
    rm -f "$M3_SIDS"
}
trap finish EXIT

hr; echo "Milestone 3 restart test   $(ts)"; hr
for c in reservation_web reservation_processor reservation_db reservation_redis; do
    printf '  %-22s %s\n' "$c" "$(health "$c")"
done

echo
echo "Redis persistence, live values (CONFIG GET):"
r_admin CONFIG GET appendonly | paste - - | sed 's/^/  /'
r_admin CONFIG GET appendfsync | paste - - | sed 's/^/  /'
r_admin CONFIG GET save | paste - - | sed 's/^/  /'
r_admin CONFIG GET dir | paste - - | sed 's/^/  /'
echo "  aof_enabled: $(r_admin INFO persistence | tr -d '\r' | awk -F: '/^aof_enabled/{print $2}')"

cleanup_m3
r_admin DEL "$PROBE" >/dev/null

# --- 1. one confirmed reservation ------------------------------------------
hr; echo "Step 1: make one confirmed reservation"
make_attendee TST-9101
EVT=$(make_event RST 5)
KEY=$(new_key)
SID=$(send_request TST-9101 "$EVT" "$KEY")
say "web     XADD $STREAM id=$SID request_key=$KEY event=$EVT attendee=TST-9101"
if ! DEC=$(wait_decided "$KEY" 30); then
    echo "FAIL: the processor didn't decide the request within 30 s. Is reservation_processor up?"
    exit 1
fi
RID=${DEC%%|*}; OUT=${DEC##*|}
say "db      request_id=REQ-$RID outcome=$OUT"
[[ "$OUT" == ACCEPTED ]] || { echo "FAIL: expected ACCEPTED, got $OUT"; exit 1; }
SEAT0=$(pg "SELECT reservation_id || ' reserved_at=' || reserved_at FROM fanfest.reservation WHERE request_id = $RID")
say "db      reservation $SEAT0"

# --- 2. one pending (delivered, unacked) message ---------------------------
hr; echo "Step 2: leave one message pending on $PROBE (group $PROBE_GROUP)"
r_admin XGROUP CREATE "$PROBE" "$PROBE_GROUP" '$' MKSTREAM >/dev/null
PSID=$(r_admin XADD "$PROBE" '*' label "M3 restart probe" request_key "$(new_key)")
r_admin XREADGROUP GROUP "$PROBE_GROUP" m3-holder COUNT 1 STREAMS "$PROBE" '>' >/dev/null
say "redis   probe message $PSID delivered to consumer m3-holder, not acked"

check() {   # label
    local seat count pend pid qlen qpend hashes
    seat=$(pg "SELECT r.reservation_id || ' REQ-' || rr.request_id || ' ' || rr.outcome
                 FROM fanfest.reservation r JOIN fanfest.reservation_request rr USING (request_id)
                WHERE rr.request_key = '$KEY'" 2>&1)
    count=$(pg "SELECT reserved_count || '/' || capacity FROM fanfest.event WHERE event_code = '$EVT'" 2>&1)
    pend=$(r_admin XPENDING "$PROBE" "$PROBE_GROUP" 2>&1 | head -1)
    pid=$(r_admin XPENDING "$PROBE" "$PROBE_GROUP" - + 10 2>&1 | head -1)
    qlen=$(r_admin XLEN "$STREAM" 2>&1)
    qpend=$(r_admin XPENDING "$STREAM" "$GROUP" 2>&1 | head -1)
    hashes=$(r_admin --scan --pattern 'fanfest:pending:*' 2>/dev/null | wc -l)

    if [[ "$seat" == *"REQ-$RID ACCEPTED"* ]]; then
        echo "  confirmed record : SURVIVED  (reservation $seat, seats $count)"
    else
        echo "  confirmed record : MISSING   ($seat)"; FAILS=$((FAILS + 1))
    fi
    if [[ "$pend" == 1 && "$pid" == "$PSID" ]]; then
        echo "  pending message  : SURVIVED  ($PSID still pending for m3-holder)"
    else
        echo "  pending message  : MISSING   (XPENDING count=$pend first=$pid)"; FAILS=$((FAILS + 1))
    fi
    echo "  real queue       : $STREAM length=$qlen, unacked in group $GROUP=$qpend, fanfest:pending:* hashes=$hashes"
}

hr; echo "Before any restart"
check

# --- 3. restart one at a time ----------------------------------------------
for svc in web processor db redis; do
    c="reservation_$svc"
    hr; echo "Restart: docker compose restart $svc"
    before=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    say "restarting $svc"
    docker compose restart "$svc" >/dev/null 2>&1
    case $svc in
        web)       wait_web ;;
        processor) wait_processor ;;
        *)         wait_healthy "$c" 90 ;;
    esac || { echo "  FAIL: $c did not come back"; FAILS=$((FAILS + 1)); }
    after=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    say "$svc is back: $(health "$c")  (started $before -> $after)"
    [[ "$before" != "$after" ]] || { echo "  FAIL: start time unchanged, restart didn't happen"; FAILS=$((FAILS + 1)); }
    check
done

# --- 4. still working afterwards -------------------------------------------
hr; echo "After all restarts: one more request through the queue"
wait_processor || true
KEY2=$(new_key)
SID2=$(send_request TST-9101 "$EVT" "$KEY2")
say "web     XADD id=$SID2 request_key=$KEY2 (same attendee and event: expect REJECTED_DUPLICATE)"
if DEC2=$(wait_decided "$KEY2" 60); then
    say "db      REQ-${DEC2%%|*} outcome=${DEC2##*|}"
    [[ "${DEC2##*|}" == REJECTED_* ]] || { echo "  FAIL: expected a rejection, got ${DEC2##*|}"; FAILS=$((FAILS + 1)); }
else
    echo "  FAIL: not decided within 60 s after the restarts"; FAILS=$((FAILS + 1))
fi
echo "  seats now: $(pg "SELECT reserved_count || '/' || capacity FROM fanfest.event WHERE event_code = '$EVT'") (must still be 1/5)"

hr
if ((FAILS == 0)); then
    echo "RESULT: PASS. The confirmed record and the pending message survived all 4 restarts."
else
    echo "RESULT: FAIL ($FAILS check(s) failed, see above)."
fi
echo "Clean-up: test event $EVT, attendee TST-9101, their requests, seats, Redis keys and the probe stream are deleted."
exit $((FAILS > 0))
