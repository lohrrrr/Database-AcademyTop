#!/usr/bin/env python3
"""Create the project database and apply its PostgreSQL schema."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path


DATABASE = "warehouse_academy"
SCHEMA_FILE = Path(__file__).with_name("schema.sql")


def run_psql(*arguments: str) -> str:
    command = [
        shutil.which("psql") or "psql",
        "-X",
        "-w",
        "-v",
        "ON_ERROR_STOP=1",
        "-U",
        os.environ.get("PGUSER", "admin"),
        *arguments,
    ]
    result = subprocess.run(command, check=False, capture_output=True, text=True)
    if result.returncode:
        message = result.stderr.strip() or result.stdout.strip()
        raise RuntimeError(message or f"psql exited with status {result.returncode}")
    if result.stderr.strip():
        print(result.stderr.strip(), file=sys.stderr)
    return result.stdout.strip()


def main() -> int:
    if shutil.which("psql") is None:
        print("psql was not found. Install the PostgreSQL client first.", file=sys.stderr)
        return 1

    try:
        exists = run_psql(
            "-d",
            "postgres",
            "-Atqc",
            f"SELECT 1 FROM pg_database WHERE datname = '{DATABASE}'",
        )
        if exists != "1":
            run_psql("-d", "postgres", "-c", f'CREATE DATABASE "{DATABASE}"')
            print(f"Created database: {DATABASE}")
        else:
            print(f"Database already exists: {DATABASE}")

        run_psql("-d", DATABASE, "-f", str(SCHEMA_FILE))
        checked = run_psql(
            "-d",
            DATABASE,
            "-Atqc",
            """
            SELECT (
                (SELECT count(*) FROM information_schema.tables
                 WHERE table_schema = 'public' AND table_type = 'BASE TABLE') = 12
                AND (SELECT count(*) FROM information_schema.views
                     WHERE table_schema = 'public') = 2
                 AND (SELECT count(*) FROM pg_proc WHERE proname IN
                     ('reserve_order', 'receive_shipment', 'dispatch_transfer',
                      'receive_transfer', 'write_off_stock')) = 5
                 AND (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgname IN
                     ('trg_guard_order_status', 'trg_guard_order_items',
                      'trg_apply_order_stock_movement', 'trg_guard_shipment_status',
                      'trg_guard_shipment_items', 'trg_guard_transfer_status',
                      'trg_guard_transfer_items')) = 7
            )
            """,
        )
        if checked != "t":
            raise RuntimeError("Schema smoke test failed: expected tables, views, function, or trigger are missing")
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"Database setup failed: {error}", file=sys.stderr)
        if "password" in str(error).lower() or "authentication" in str(error).lower():
            print("Set PGPASSWORD in the current terminal and run the script again.", file=sys.stderr)
        return 1

    print(f"Schema applied and verified in database: {DATABASE}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())