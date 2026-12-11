#!/usr/bin/env bash
# Shared helpers for the Milestone 3 scripts (restart_tests.sh, replication.sh,
# incident.sh). Source it; don't run it.
#
# Everything goes through `docker exec`, so no host ports or Python are needed:
#   PostgreSQL  psql inside reservation_db as $DB_USER (the superuser, like Init_DB.py)
#   Redis       redis-cli inside reservation_redis, as `web` to send a request the
#               way src/includes/data.php enqueue() does, and as `admin` to read
#               and clean up.
# Test data: [TEST FIXTURE] events with codes TST-M3-... and temporary attendees
# TST-9101..TST-9103 (the M2 tests use TST-9001..TST-9025). cleanup_m3 deletes
# them with their requests, seats and Redis keys.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 2

if [[ ! -f .env ]]; then
    echo "No .env in $ROOT. See README section 1." >&2
    exit 2
fi
set -a
# shellcheck disable=SC1091
. ./.env
set +a

STREAM=fanfest:requests
GROUP=processors
PROCESSOR_CONSUMER=reservation_processor-1

ts()   { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
say()  { printf '%s  %s\n' "$(ts)" "$*"; }
hr()   { printf '%s\n' "------------------------------------------------------------------------"; }

# psql as the superuser; -tA gives bare values, fields separated by |
pg() {
    docker exec reservation_db psql -X -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" -tA -c "$1"
}

r_admin() {
    docker exec -e REDISCLI_AUTH="$REDIS_ADMIN_PASSWORD" "${REDIS_CONTAINER:-reservation_redis}" \
        redis-cli --no-auth-warning --user admin "$@"
}
r_web() {
    docker exec -e REDISCLI_AUTH="$REDIS_WEB_PASSWORD" reservation_redis \
        redis-cli --no-auth-warning --user web "$@"
}

new_key() { cat /proc/sys/kernel/random/uuid; }

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null; }

wait_healthy() {   # container, seconds
    local c=$1 n=${2:-90} i
    for ((i = 0; i < n; i++)); do
        case "$(health "$c")" in healthy|running) return 0 ;; esac
        sleep 1
    done
    return 1
}

wait_web() {       # the website answers on 127.0.0.1:8888
    local i code
    for ((i = 0; i < 60; i++)); do
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8888/ || true)
        [[ "$code" =~ ^(200|302|303)$ ]] && return 0
        sleep 1
    done
    return 1
}

wait_processor() { # the processor sets its heartbeat key once it is in its loop
    local i
    for ((i = 0; i < 60; i++)); do
        [[ "$(r_admin EXISTS "fanfest:processor:heartbeat:$PROCESSOR_CONSUMER" 2>/dev/null)" == 1 ]] && return 0
        sleep 1
    done
    return 1
}

# --- test data -------------------------------------------------------------
make_attendee() {  # code
    pg "INSERT INTO fanfest.attendee (attendee_code, first_name, last_name, email, is_test_fixture)
        VALUES ('$1', 'M3', 'Tester ' || right('$1', 4), 'm3.tester' || right('$1', 4) || '@fanfest.example', true)
        ON CONFLICT (attendee_code) DO NOTHING" >/dev/null
}

make_event() {     # label capacity -> prints the event code
    local code
    code="TST-M3-$1-$(openssl rand -hex 2 | tr a-f A-F)"
    pg "INSERT INTO fanfest.event (event_code, event_name, location_id, capacity, starts_at, registration_open, dataset_kind)
        SELECT '$code', '[TEST FIXTURE] M3 $1 $code', location_id, $2, now() + interval '30 days', true, 'TEST_FIXTURE'
          FROM fanfest.campus_location WHERE location_name = 'North Campus'" >/dev/null
    echo "$code"
}

# Queue a reservation request exactly like enqueue() in src/includes/data.php,
# as the Redis user `web`. Prints the stream id.
send_request() {   # attendee event_code request_key
    local att=$1 evt=$2 key=$3 now payload sid
    now=$(ts)
    payload=$(printf '{"schema_version":1,"type":"reservation.requested","request_key":"%s","attendee_code":"%s","event_code":"%s","channel":"web","submitted_at":"%s","producer":"web"}' \
        "$key" "$att" "$evt" "$now")
    sid=$(r_web XADD "$STREAM" MAXLEN '~' 100000 '*' payload "$payload") || return 1
    r_web HSET "fanfest:pending:$key" status pending type reservation.requested \
        attendee_code "$att" event_code "$evt" submitted_at "$now" stream_id "$sid" >/dev/null
    r_web EXPIRE "fanfest:pending:$key" 604800 >/dev/null
    r_web SADD "fanfest:attendee:$att:pending" "$key" >/dev/null
    r_web EXPIRE "fanfest:attendee:$att:pending" 604800 >/dev/null
    echo "$sid" >> "${M3_SIDS:-/dev/null}"
    echo "$sid"
}

decision() {       # request_key -> "request_id|outcome" or empty
    pg "SELECT request_id, outcome FROM fanfest.reservation_request WHERE request_key = '$1'"
}

wait_decided() {   # request_key seconds
    local i out
    for ((i = 0; i < ${2:-30}; i++)); do
        out=$(decision "$1")
        [[ -n "$out" ]] && { echo "$out"; return 0; }
        sleep 1
    done
    return 1
}

cleanup_m3() {
    local keys
    pg "DELETE FROM fanfest.reservation_cancellation WHERE request_id IN (SELECT request_id FROM fanfest.reservation_request rr JOIN fanfest.event e USING (event_id) WHERE e.event_code LIKE 'TST-M3-%');
        DELETE FROM fanfest.reservation WHERE event_id IN (SELECT event_id FROM fanfest.event WHERE event_code LIKE 'TST-M3-%');
        DELETE FROM fanfest.reservation_request WHERE event_id IN (SELECT event_id FROM fanfest.event WHERE event_code LIKE 'TST-M3-%');
        DELETE FROM fanfest.event WHERE event_code LIKE 'TST-M3-%';
        DELETE FROM fanfest.reservation_request WHERE attendee_id IN (SELECT attendee_id FROM fanfest.attendee WHERE attendee_code IN ('TST-9101','TST-9102','TST-9103'));
        DELETE FROM fanfest.attendee WHERE attendee_code IN ('TST-9101','TST-9102','TST-9103');" >/dev/null 2>&1
    for a in TST-9101 TST-9102 TST-9103; do
        for k in $(r_admin SMEMBERS "fanfest:attendee:$a:pending" 2>/dev/null); do
            r_admin DEL "fanfest:pending:$k" >/dev/null 2>&1
        done
        r_admin DEL "fanfest:attendee:$a:pending" >/dev/null 2>&1
    done
    if [[ -n "${M3_SIDS:-}" && -s "$M3_SIDS" ]]; then
        while read -r sid; do
            r_admin XACK "$STREAM" "$GROUP" "$sid" >/dev/null 2>&1
            r_admin XDEL "$STREAM" "$sid" >/dev/null 2>&1
        done < "$M3_SIDS"
    fi
}
