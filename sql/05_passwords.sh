#!/bin/sh
# Sets passwords from the db container's environment (from .env via
# docker-compose.yml):
#   DB_WEB_PASSWORD, DB_PROCESSOR_PASSWORD  -> app roles fanfest_web, fanfest_processor
#   DEMO_ATTENDEE_PASSWORD                  -> sign-in password for every demo attendee
#
# The postgres image runs this once, on the first `docker compose up`, after
# the .sql files in this folder. Init_DB.py does the same thing when it resets
# the database, so this file is only for the first start.
set -e

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v web_pw="$DB_WEB_PASSWORD" -v processor_pw="$DB_PROCESSOR_PASSWORD" \
     -v demo_pw="$DEMO_ATTENDEE_PASSWORD" <<'EOSQL'
ALTER ROLE fanfest_web       PASSWORD :'web_pw';
ALTER ROLE fanfest_processor PASSWORD :'processor_pw';
\o /dev/null
SELECT fanfest.set_attendee_password(attendee_code, :'demo_pw')
  FROM fanfest.attendee
 WHERE NOT is_test_fixture;
\o
EOSQL
