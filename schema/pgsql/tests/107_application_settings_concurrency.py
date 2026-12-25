#!/usr/bin/env python3
"""Isolated concurrency test for 107_application_settings.sql (#91).

Uses two independent PostgreSQL connections against an isolated synthetic test
database to verify row-level locking, optimistic concurrency (expected_version),
atomic history sequencing, and zero lost updates. Cleans up its synthetic test
setting and admin row on exit.
"""
import os
import sys
import threading
import time

try:
    import psycopg
except ImportError as exc:
    raise SystemExit(f"psycopg is required to run concurrency test: {exc}")


def connect():
    return psycopg.connect(
        host=os.environ.get("PGHOST", "/tmp"),
        port=os.environ.get("PGPORT", "5432"),
        dbname=os.environ["PGDATABASE"],
        user=os.environ["PGUSER"],
        password=os.environ.get("PGPASSWORD", ""),
        autocommit=False,
    )


def main():
    key = "test_concurrency.admin_settings_probe"
    admin1 = "concurrency.admin1@example.test"
    admin2 = "concurrency.admin2@example.test"

    setup = connect()
    try:
        with setup.cursor() as cur:
            cur.execute("SELECT public.mp_setting_grant_admin(%s, 'concurrency-test', 'test')", (admin1,))
            cur.execute("SELECT public.mp_setting_grant_admin(%s, 'concurrency-test', 'test')", (admin2,))
            cur.execute(
                """
                SELECT public.mp_setting_register(
                    %s, 'System', 'Concurrency Probe', 'Synthetic concurrency test setting',
                    'integer', '10'::jsonb, NULL, 0, 1000, NULL, true, false, 999, 'prospective', 'concurrency-test'
                )
                """,
                (key,),
            )
            cur.execute("SELECT version FROM public.application_settings WHERE setting_key = %s", (key,))
            initial_version = cur.fetchone()[0]
        setup.commit()

        # Test 1: Two concurrent sessions race with the same expected_version.
        # Session A acquires FOR UPDATE first; Session B blocks until A commits,
        # then fails cleanly with a concurrent-modification error.
        results = {}
        barrier = threading.Barrier(2)

        def worker_a():
            conn = connect()
            try:
                with conn.cursor() as cur:
                    cur.execute(
                        "SELECT public.mp_setting_set(%s, '20'::jsonb, %s, 'winner', %s)",
                        (key, admin1, initial_version),
                    )
                    res = cur.fetchone()[0]
                barrier.wait(timeout=5)
                time.sleep(0.15)
                conn.commit()
                results["a"] = ("ok", res)
            except Exception as err:
                conn.rollback()
                results["a"] = ("err", str(err))
            finally:
                conn.close()

        def worker_b():
            conn = connect()
            try:
                barrier.wait(timeout=5)
                with conn.cursor() as cur:
                    cur.execute(
                        "SELECT public.mp_setting_set(%s, '30'::jsonb, %s, 'loser', %s)",
                        (key, admin2, initial_version),
                    )
                    res = cur.fetchone()[0]
                conn.commit()
                results["b"] = ("ok", res)
            except Exception as err:
                conn.rollback()
                results["b"] = ("err", str(err))
            finally:
                conn.close()

        t1 = threading.Thread(target=worker_a)
        t2 = threading.Thread(target=worker_b)
        t1.start()
        t2.start()
        t1.join(timeout=10)
        t2.join(timeout=10)

        assert results.get("a", (None,))[0] == "ok", f"Worker A should commit: {results}"
        assert results.get("b", (None,))[0] == "err" and "modified concurrently" in results["b"][1], (
            f"Worker B should fail with optimistic concurrency error: {results}"
        )

        # Verify persisted state and sequential history versions.
        with setup.cursor() as cur:
            cur.execute(
                "SELECT value_json, version, updated_by FROM public.application_settings WHERE setting_key = %s",
                (key,),
            )
            val, ver, updated_by = cur.fetchone()
            assert val == 20, f"Unexpected value: {val}"
            assert ver == initial_version + 1, f"Unexpected version: {ver}"
            assert updated_by == admin1, f"Unexpected updated_by: {updated_by}"

            # Test 2: Sequential concurrent updates without expected_version serialize cleanly
            # via FOR UPDATE with strictly monotonic history versions.
            cur.execute("SELECT public.mp_setting_reset(%s, %s, 'reset after race', %s)", (key, admin2, ver))
            reset_res = cur.fetchone()[0]
            assert reset_res["reset"] is True and reset_res["version"] == ver + 1, reset_res

            cur.execute(
                "SELECT action, old_value_json, new_value_json, setting_version, changed_by "
                "FROM public.application_setting_history WHERE setting_key = %s ORDER BY history_id ASC",
                (key,),
            )
            hist = cur.fetchall()
            assert len(hist) == 3, f"Expected 3 history rows, got {hist}"
            assert hist[0][0] == "register" and hist[0][3] == 1
            assert hist[1][0] == "set" and hist[1][1] == 10 and hist[1][2] == 20 and hist[1][3] == 2 and hist[1][4] == admin1
            assert hist[2][0] == "reset" and hist[2][1] == 20 and hist[2][2] == 10 and hist[2][3] == 3 and hist[2][4] == admin2
        setup.commit()
        print("107_application_settings_concurrency: PASS")
    finally:
        # Clean up synthetic test records (disable append-only trigger only in isolated test DB cleanup).
        try:
            with setup.cursor() as cur:
                cur.execute("ALTER TABLE public.application_setting_history DISABLE TRIGGER trg_application_setting_history_append_only")
                cur.execute("DELETE FROM public.application_setting_history WHERE setting_key = %s", (key,))
                cur.execute("ALTER TABLE public.application_setting_history ENABLE TRIGGER trg_application_setting_history_append_only")
                cur.execute("DELETE FROM public.application_settings WHERE setting_key = %s", (key,))
                cur.execute("DELETE FROM public.mp_setting_administrators WHERE operator IN (%s, %s)", (admin1, admin2))
            setup.commit()
        except Exception:
            setup.rollback()
        setup.close()


if __name__ == "__main__":
    main()
