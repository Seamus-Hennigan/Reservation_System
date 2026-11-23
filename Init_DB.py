"""
Initialize the reservation system database.

Connects to the PostgreSQL container from docker-compose.yml (exposed on
127.0.0.1:5432) and creates the tables listed in TABLES below.

Usage:
    pip install "psycopg[binary]"
    docker compose up -d db
    python Init_DB.py
"""

import os
from pathlib import Path

import psycopg


def load_env(path: Path = Path(__file__).parent / ".env") -> None:
    """Load KEY=VALUE pairs from .env into os.environ (without overwriting)."""
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


# ---------------------------------------------------------------------------
# Table definitions — fill these in.
# Order matters: create tables before any table that references them.
# ---------------------------------------------------------------------------
TABLES = {
    "example": """
        CREATE TABLE IF NOT EXISTS example (
            id          SERIAL PRIMARY KEY,
            created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
            -- add columns here
        );
    """,
    # "users": """
    #     CREATE TABLE IF NOT EXISTS users (
    #         ...
    #     );
    # """,
}


def main() -> None:
    load_env()

    conninfo = {
        "host": os.getenv("DB_HOST", "localhost"),
        "port": os.getenv("DB_PORT", "5432"),
        "dbname": os.environ["DB_NAME"],
        "user": os.environ["DB_USER"],
        "password": os.environ["DB_PASSWORD"],
    }

    # One transaction: if any table fails, nothing is created.
    with psycopg.connect(**conninfo) as conn:
        with conn.cursor() as cur:
            for name, ddl in TABLES.items():
                print(f"Creating table: {name}")
                cur.execute(ddl)
    print("Database initialized.")


if __name__ == "__main__":
    main()
