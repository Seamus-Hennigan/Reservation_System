"""
Initialize (or reset) the Campus Fan Fest reservation database.

Runs every .sql file in ./sql in name order (01_schema, 02_seed..., 03_seed...,
04_roles) against the PostgreSQL container from docker-compose.yml, then sets
passwords from .env: the app roles fanfest_web and fanfest_processor
(DB_WEB_PASSWORD, DB_PROCESSOR_PASSWORD), and the sign-in password of every
demo attendee (DEMO_ATTENDEE_PASSWORD).

WARNING: 01_schema.sql starts with DROP SCHEMA fanfest CASCADE, so running this
deletes all existing reservations and reloads the demo data.

Usage:
    docker compose up -d db
    python Init_DB.py            # asks for confirmation
    python Init_DB.py --yes      # no prompt
"""

import os
import sys
from pathlib import Path

import psycopg
from psycopg import sql

ROOT = Path(__file__).parent
SQL_DIR = ROOT / "sql"

# App role -> .env variable holding its password (roles created by sql/04_roles.sql)
ROLE_PASSWORDS = {
    "fanfest_web": "DB_WEB_PASSWORD",
    "fanfest_processor": "DB_PROCESSOR_PASSWORD",
}


def load_env(path: Path = ROOT / ".env") -> None:
    """Load KEY=VALUE pairs from .env into os.environ (without overwriting)."""
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def main() -> int:
    load_env()

    sql_files = sorted(SQL_DIR.glob("*.sql"))
    if not sql_files:
        print(f"No .sql files found in {SQL_DIR}")
        return 1

    required = ("DB_NAME", "DB_USER", "DB_PASSWORD", "DEMO_ATTENDEE_PASSWORD", *ROLE_PASSWORDS.values())
    missing = [k for k in required if not os.getenv(k)]
    if missing:
        print(f"Missing {', '.join(missing)} (set them in .env)")
        return 1
    if len(os.environ["DEMO_ATTENDEE_PASSWORD"]) < 8:
        print("DEMO_ATTENDEE_PASSWORD must be at least 8 characters (set it in .env)")
        return 1

    if "--yes" not in sys.argv:
        answer = input(f"This drops and recreates the fanfest schema in {os.environ['DB_NAME']}. Continue? [y/N] ")
        if answer.strip().lower() != "y":
            print("Cancelled.")
            return 0

    conninfo = {
        "host": os.getenv("DB_HOST_LOCAL", "localhost"),
        "port": os.getenv("DB_PORT_LOCAL", "5432"),
        "dbname": os.environ["DB_NAME"],
        "user": os.environ["DB_USER"],
        "password": os.environ["DB_PASSWORD"],
    }

    # One transaction: if any file fails, the database is left as it was.
    with psycopg.connect(**conninfo) as conn:
        for path in sql_files:
            print(f"Running {path.name}")
            conn.execute(path.read_text())
        for role, env_var in ROLE_PASSWORDS.items():
            print(f"Setting password for {role}")
            conn.execute(
                sql.SQL("ALTER ROLE {} PASSWORD {}").format(
                    sql.Identifier(role), sql.Literal(os.environ[env_var])
                )
            )
        demo = conn.execute(
            "SELECT fanfest.set_attendee_password(attendee_code, %s) "
            "FROM fanfest.attendee WHERE NOT is_test_fixture",
            (os.environ["DEMO_ATTENDEE_PASSWORD"],),
        ).fetchall()
        print(f"Set the demo sign-in password for {len(demo)} attendees")

    with psycopg.connect(**conninfo) as conn:
        rows = conn.execute(
            "SELECT event_code, reserved_count, capacity, status "
            "FROM fanfest.v_event_availability ORDER BY event_code"
        ).fetchall()

    print("\nDatabase initialized. Event availability:")
    for code, reserved, cap, status in rows:
        print(f"  {code:<12} {reserved:>3}/{cap:<3} {status}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
