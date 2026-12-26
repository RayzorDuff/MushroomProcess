#!/usr/bin/env python3
"""Isolated concurrency test for 110_lifecycle_state_reconciliation.sql (#208).

Uses two independent PostgreSQL connections against an isolated synthetic test
database to verify:
  1. Concurrent state corrections on the same lot serialize via FOR UPDATE;
     exactly one commits and the second fails cleanly with a stale-state error.
  2. Concurrent policy updates with expected_version serialize cleanly.
Cleans up all synthetic test rows on exit.
"""
import json
import os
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
    op1 = "conc110.op1@example.test"
    op2 = "conc110.op2@example.test"
    lot_code = "LOT-CONC110-001"
    loc_name = "Conc 110 Fruiting Room"

    setup = connect()
    lot_id = None
    loc_id = None
    try:
        with setup.cursor() as cur:
            cur.execute("SELECT public.mp_setting_grant_admin(%s, 'conc-110', 'test')", (op1,))
            cur.execute("SELECT public.mp_setting_grant_admin(%s, 'conc-110', 'test')", (op2,))
            cur.execute("SELECT nocopk FROM public.strains WHERE active ORDER BY nocopk LIMIT 1")
            strain_id = cur.fetchone()[0]
            cur.execute("SELECT nocopk FROM public.items WHERE category = 'fruiting_block' ORDER BY nocopk LIMIT 1")
            item_id = cur.fetchone()[0]
            cur.execute(
                "INSERT INTO public.locations (name, active, type) VALUES (%s, true, 'Production') RETURNING nocopk",
                (loc_name,),
            )
            loc_id = cur.fetchone()[0]
            cur.execute(
                "SELECT public.mp_reconciliation_location_state_set(%s, 'Fruiting', true, %s, 'conc seed')",
                (loc_id, op1),
            )
            cur.execute(
                """
                INSERT INTO public.lots (
                  lot_id, item_id, item_name_mat, item_category_mat,
                  strain_id, strain_species_strain_mat, status, location_id, qty
                ) VALUES (%s, %s, 'Conc FB', 'fruiting_block', %s, 'Synthetic', 'Colonizing', %s, 1)
                RETURNING nocopk
                """,
                (lot_code, item_id, strain_id, loc_id),
            )
            lot_id = cur.fetchone()[0]
        setup.commit()

        # Test 1: Two concurrent operators confirm Colonizing -> Fruiting on the same lot.
        results = {}
        barrier = threading.Barrier(2)

        def corr_worker(name, operator, key, delay):
            conn = connect()
            try:
                if delay == 0:
                    with conn.cursor() as cur:
                        cur.execute(
                            "SELECT public.mp_lot_correct_lifecycle_state(%s::jsonb)",
                            (json.dumps({
                                "lot_nocopk": lot_id,
                                "expected_current_status": "Colonizing",
                                "target_status": "Fruiting",
                                "correction_source": "inventory_reconciliation",
                                "operator": operator,
                                "location_id": loc_id,
                                "expected_policy_version": 1,
                                "idempotency_key": key,
                            }),),
                        )
                        res = cur.fetchone()[0]
                    barrier.wait(timeout=5)
                    time.sleep(0.15)
                    conn.commit()
                    results[name] = ("ok", res)
                else:
                    barrier.wait(timeout=5)
                    with conn.cursor() as cur:
                        cur.execute(
                            "SELECT public.mp_lot_correct_lifecycle_state(%s::jsonb)",
                            (json.dumps({
                                "lot_nocopk": lot_id,
                                "expected_current_status": "Colonizing",
                                "target_status": "Fruiting",
                                "correction_source": "inventory_reconciliation",
                                "operator": operator,
                                "location_id": loc_id,
                                "expected_policy_version": 1,
                                "idempotency_key": key,
                            }),),
                        )
                        res = cur.fetchone()[0]
                    conn.commit()
                    results[name] = ("ok", res)
            except Exception as err:
                conn.rollback()
                results[name] = ("err", str(err))
            finally:
                conn.close()

        t1 = threading.Thread(target=corr_worker, args=("a", op1, "conc110-k1", 0))
        t2 = threading.Thread(target=corr_worker, args=("b", op2, "conc110-k2", 1))
        t1.start()
        t2.start()
        t1.join(timeout=10)
        t2.join(timeout=10)

        assert results.get("a", (None,))[0] == "ok", f"Worker A should succeed: {results}"
        assert results.get("b", (None,))[0] == "err" and "changed concurrently" in results["b"][1], (
            f"Worker B must fail with stale-state error: {results}"
        )

        # Verify exactly ONE correction record and ONE LifecycleStateCorrected event exist.
        with setup.cursor() as cur:
            cur.execute("SELECT count(*) FROM public.mp_lot_lifecycle_state_corrections WHERE lot_nocopk = %s", (lot_id,))
            assert cur.fetchone()[0] == 1, "Expected exactly 1 correction row"
            cur.execute("SELECT count(*) FROM public.events WHERE lot_id = %s AND type = 'LifecycleStateCorrected'", (lot_id,))
            assert cur.fetchone()[0] == 1, "Expected exactly 1 LifecycleStateCorrected event"
            cur.execute("SELECT status, beganfruiting_at FROM public.lots WHERE nocopk = %s", (lot_id,))
            st, bf = cur.fetchone()
            assert st == "Fruiting" and bf is None, f"Unexpected lot state: {st}, {bf}"

        # Test 2: Concurrent policy edits with same expected_version=1
        pol_results = {}
        barrier2 = threading.Barrier(2)

        def pol_worker(name, operator, status, delay):
            conn = connect()
            try:
                if delay == 0:
                    with conn.cursor() as cur:
                        cur.execute(
                            "SELECT public.mp_reconciliation_location_state_set(%s, %s, true, %s, 'race', 1)",
                            (loc_id, status, operator),
                        )
                        res = cur.fetchone()[0]
                    barrier2.wait(timeout=5)
                    time.sleep(0.15)
                    conn.commit()
                    pol_results[name] = ("ok", res)
                else:
                    barrier2.wait(timeout=5)
                    with conn.cursor() as cur:
                        cur.execute(
                            "SELECT public.mp_reconciliation_location_state_set(%s, %s, true, %s, 'race', 1)",
                            (loc_id, status, operator),
                        )
                        res = cur.fetchone()[0]
                    conn.commit()
                    pol_results[name] = ("ok", res)
            except Exception as err:
                conn.rollback()
                pol_results[name] = ("err", str(err))
            finally:
                conn.close()

        p1 = threading.Thread(target=pol_worker, args=("a", op1, "ColdShock", 0))
        p2 = threading.Thread(target=pol_worker, args=("b", op2, "Fridge", 1))
        p1.start()
        p2.start()
        p1.join(timeout=10)
        p2.join(timeout=10)

        assert pol_results.get("a", (None,))[0] == "ok", f"Policy worker A should succeed: {pol_results}"
        assert pol_results.get("b", (None,))[0] == "err" and "modified concurrently" in pol_results["b"][1], (
            f"Policy worker B must fail with concurrent-modification error: {pol_results}"
        )

        print("110_lifecycle_state_reconciliation_concurrency.py passed")
    finally:
        # Clean up synthetic rows (temporarily disable append-only triggers only in isolated test cleanup).
        try:
            with setup.cursor() as cur:
                if lot_id is not None:
                    cur.execute("ALTER TABLE public.mp_lot_lifecycle_state_corrections DISABLE TRIGGER trg_mp_lot_lifecycle_state_corrections_append_only")
                    cur.execute("DELETE FROM public.mp_lot_lifecycle_state_corrections WHERE lot_nocopk = %s", (lot_id,))
                    cur.execute("ALTER TABLE public.mp_lot_lifecycle_state_corrections ENABLE TRIGGER trg_mp_lot_lifecycle_state_corrections_append_only")
                    cur.execute("DELETE FROM public._m2m_lots_events_events WHERE lots_id = %s OR events_id IN (SELECT nocopk FROM public.events WHERE lot_id = %s)", (lot_id, lot_id))
                    cur.execute("DELETE FROM public._m2m_events_lots_lot_id WHERE lots_id = %s OR events_id IN (SELECT nocopk FROM public.events WHERE lot_id = %s)", (lot_id, lot_id))
                    cur.execute("DELETE FROM public.events WHERE lot_id = %s", (lot_id,))
                    cur.execute("DELETE FROM public._m2m_lots_locations_location_id WHERE lots_id = %s", (lot_id,))
                    cur.execute("DELETE FROM public._m2m_locations_lots_lots WHERE lots_id = %s", (lot_id,))
                    cur.execute("DELETE FROM public._m2m_lots_items_item_id WHERE lots_id = %s", (lot_id,))
                    cur.execute("DELETE FROM public._m2m_lots_strains_strain_id WHERE lots_id = %s", (lot_id,))
                    cur.execute("DELETE FROM public.lots WHERE nocopk = %s", (lot_id,))
                if loc_id is not None:
                    cur.execute("ALTER TABLE public.mp_reconciliation_location_state_policy_history DISABLE TRIGGER trg_mp_reconciliation_location_state_policy_history_append_only")
                    cur.execute("DELETE FROM public.mp_reconciliation_location_state_policy_history WHERE location_id = %s", (loc_id,))
                    cur.execute("ALTER TABLE public.mp_reconciliation_location_state_policy_history ENABLE TRIGGER trg_mp_reconciliation_location_state_policy_history_append_only")
                    cur.execute("DELETE FROM public.mp_reconciliation_location_state_policies WHERE location_id = %s", (loc_id,))
                    cur.execute("DELETE FROM public.locations WHERE nocopk = %s", (loc_id,))
                cur.execute("DELETE FROM public.mp_setting_administrators WHERE operator IN (%s, %s)", (op1, op2))
            setup.commit()
        finally:
            setup.close()


if __name__ == "__main__":
    main()
