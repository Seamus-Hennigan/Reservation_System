#!/usr/bin/env bash
# Milestone 3: Redis replication demo.
#
# 1. Starts a temporary replica (docker-compose.replica.yml) of the main Redis.
# 2. Writes labeled test keys (fanfest:m3:repl:*) on the primary.
# 3. Shows that they appear on the replica, and the replication offsets (lag).
# 4. Stops the primary (docker compose stop redis) and prints what the replica
#    still shows. It also tries one write on the replica, which is refused.
# 5. Starts the primary again, deletes the test keys and removes the replica.
#
# While the primary is stopped (about 10 s) the website can't queue requests
# and the processor logs redis.unavailable. Both recover on their own when it
# is back. Run from the project folder, with the system up:
#   bash tests/m3/replication.sh

# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

DC=(docker compose -f docker-compose.yml -f docker-compose.replica.yml)
REPLICA=reservation_redis_replica
FAILS=0
rep() { docker exec "$REPLICA" redis-cli "$@"; }

finish() {
    if [[ "$(health reservation_redis)" != healthy ]]; then
        say "restoring the primary: docker compose start redis"
        docker compose start redis >/dev/null 2>&1
        wait_healthy reservation_redis 90
    fi
    r_admin DEL fanfest:m3:repl:label fanfest:m3:repl:hash fanfest:m3:repl:stream >/dev/null 2>&1
    "${DC[@]}" rm -sf redis-replica >/dev/null 2>&1
    say "clean-up: test keys deleted on the primary, replica container removed"
}
trap finish EXIT

hr; echo "Milestone 3 replication demo   $(ts)"; hr

# --- 1. start the replica -------------------------------------------------
say "starting the replica: docker compose -f docker-compose.yml -f docker-compose.replica.yml up -d --no-deps redis-replica"
"${DC[@]}" up -d --no-deps redis-replica >/dev/null 2>&1 || { echo "FAIL: replica didn't start"; exit 1; }
for ((i = 0; i < 30; i++)); do
    [[ "$(rep INFO replication 2>/dev/null | tr -d '\r' | awk -F: '/^master_link_status/{print $2}')" == up ]] && break
    sleep 1
done
echo "Replica INFO replication:"
rep INFO replication | tr -d '\r' | grep -E '^(role|master_host|master_link_status|master_sync_in_progress|slave_repl_offset)' | sed 's/^/  /'
echo "Primary INFO replication:"
r_admin INFO replication | tr -d '\r' | grep -E '^(role|connected_slaves|slave0|master_repl_offset)' | sed 's/^/  /'

# --- 2. labeled test keys on the primary ------------------------------------
hr; echo "Step 2: write labeled test keys on the PRIMARY"
LABEL="M3 replication test written $(ts)"
r_admin SET fanfest:m3:repl:label "$LABEL" >/dev/null
r_admin HSET fanfest:m3:repl:hash purpose "M3 replication test" written_at "$(ts)" >/dev/null
SID=$(r_admin XADD fanfest:m3:repl:stream '*' label "M3 replication test entry")
say "primary SET fanfest:m3:repl:label = \"$LABEL\""
say "primary HSET fanfest:m3:repl:hash, XADD fanfest:m3:repl:stream id=$SID"
ACKED=$(r_admin WAIT 1 2000)
say "primary WAIT 1 2000 -> $ACKED replica(s) acknowledged the writes"

# --- 3. read them on the replica --------------------------------------------
hr; echo "Step 3: read the same keys on the REPLICA"
P_OFF=$(r_admin INFO replication | tr -d '\r' | awk -F: '/^master_repl_offset/{print $2}')
R_OFF=$(rep INFO replication | tr -d '\r' | awk -F: '/^slave_repl_offset/{print $2}')
echo "  offsets: primary master_repl_offset=$P_OFF replica slave_repl_offset=$R_OFF lag=$((P_OFF - R_OFF)) bytes"
GOT=$(rep GET fanfest:m3:repl:label)
echo "  GET fanfest:m3:repl:label  -> $GOT"
echo "  HGETALL fanfest:m3:repl:hash -> $(rep HGETALL fanfest:m3:repl:hash | paste -sd' ')"
echo "  XRANGE fanfest:m3:repl:stream -> $(rep XRANGE fanfest:m3:repl:stream - + | paste -sd' ')"
echo "  DBSIZE primary=$(r_admin DBSIZE) replica=$(rep DBSIZE)  (the replica copies every key, not just the test keys)"
if [[ "$GOT" == "$LABEL" ]]; then echo "  -> replicated: YES"; else echo "  -> replicated: NO"; FAILS=$((FAILS + 1)); fi

# --- 4. stop the primary ----------------------------------------------------
hr; echo "Step 4: stop the PRIMARY (docker compose stop redis)"
docker compose stop redis >/dev/null 2>&1
say "primary state: $(docker inspect -f '{{.State.Status}}' reservation_redis)"
sleep 2
echo "Replica after the primary stopped:"
rep INFO replication | tr -d '\r' | grep -E '^(role|master_link_status|master_link_down_since_seconds|slave_repl_offset)' | sed 's/^/  /'
STALE=$(rep GET fanfest:m3:repl:label)
echo "  GET fanfest:m3:repl:label -> $STALE"
echo "  HGETALL fanfest:m3:repl:hash -> $(rep HGETALL fanfest:m3:repl:hash | paste -sd' ')"
echo "  XLEN fanfest:requests -> $(rep XLEN fanfest:requests)  (the replica still has the queue, read-only)"
if [[ "$STALE" == "$LABEL" ]]; then echo "  -> replica still serves the data: YES (it may be stale from now on)"; else echo "  -> replica still serves the data: NO"; FAILS=$((FAILS + 1)); fi
W=$(rep SET fanfest:m3:repl:label overwrite 2>&1)
echo "  write on the replica: SET ... -> $W"
echo "  (no automatic failover: nothing promotes the replica, and web/processor still point at 'redis')"

# --- 5. restore ----------------------------------------------------------------
hr; echo "Step 5: start the primary again"
docker compose start redis >/dev/null 2>&1
wait_healthy reservation_redis 90 && say "primary is $(health reservation_redis)"
for ((i = 0; i < 20; i++)); do
    [[ "$(rep INFO replication 2>/dev/null | tr -d '\r' | awk -F: '/^master_link_status/{print $2}')" == up ]] && break
    sleep 1
done
echo "  replica link after the primary came back: $(rep INFO replication | tr -d '\r' | awk -F: '/^master_link_status/{print $2}')"
echo "  primary GET fanfest:m3:repl:label -> $(r_admin GET fanfest:m3:repl:label)"

hr
if ((FAILS == 0)); then echo "RESULT: PASS. Keys replicated, and the replica kept serving them (read-only) while the primary was down."
else echo "RESULT: FAIL ($FAILS check(s) failed)"; fi
exit $((FAILS > 0))
