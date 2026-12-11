#!/bin/sh
# Runs first, on the first `docker compose up` only: stop before anything is
# created if a setting from .env can't work. The schema then doesn't exist,
# so the db healthcheck fails and web/processor don't start, instead of
# running against a half-built database.
#
# To recover: fix .env, then run `python Init_DB.py` (it builds everything),
# or delete db_data/ and run `docker compose up` again.

fanfest_env_error() {
    echo "fanfest: ERROR: $1. Fix .env, then run 'python Init_DB.py' (or delete db_data/ and start again)." >&2
    exit 1
}

[ -n "$DB_WEB_PASSWORD" ]        || fanfest_env_error "DB_WEB_PASSWORD is empty"
[ -n "$DB_PROCESSOR_PASSWORD" ]  || fanfest_env_error "DB_PROCESSOR_PASSWORD is empty"
[ ${#DEMO_ATTENDEE_PASSWORD} -ge 8 ] || fanfest_env_error "DEMO_ATTENDEE_PASSWORD must be at least 8 characters"
