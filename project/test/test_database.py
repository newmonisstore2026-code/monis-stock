#!/usr/bin/env python3
"""Database tests: runs supabase_setup.sql on local Postgres 16 and calls the API functions
as different signed-in staff, exactly as the phones do."""
import json
import os
import subprocess
import sys
import uuid
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from mock_supabase import psql  # noqa: E402

DB = "nm_dbtest"
PASS, FAIL = [], []


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def admin_sql(sql):
    subprocess.run(["psql", "-h", "/tmp/pg", "-p", "54329", "-U", "postgres", "-X", "-q", "-c", sql],
                   check=True, capture_output=True)


def fresh_db():
    admin_sql(f"drop database if exists {DB}")
    admin_sql(f"create database {DB}")
    for f in (os.path.join(HERE, "supabase_stub.sql"), os.path.join(HERE, "..", "supabase_setup.sql")):
        subprocess.run(["psql", "-h", "/tmp/pg", "-p", "54329", "-U", "postgres", "-X", "-q", "-v", "ON_ERROR_STOP=1",
                        "-d", DB, "-f", f], check=True, capture_output=True)


def signup(username, full_name):
    return psql(DB, """insert into auth.users(email, encrypted_password, raw_user_meta_data)
        values (:'e', extensions.crypt('pw123456', extensions.gen_salt('bf')), :'m'::jsonb) returning id;""",
                e=f"owner+{username}@gmail.com", m=json.dumps({"username": username, "full_name": full_name}))


def call(uid, fn, p=None):
    """Returns (ok, result_or_error_message)."""
    try:
        out = psql(DB, """\\o /dev/null
begin; set local role authenticated;
select set_config('request.jwt.claims', :'c', true);
\\o
select public.""" + fn + """(p := :'j'::jsonb)::text; commit;""",
                   c=json.dumps({"sub": uid, "role": "authenticated"}), j=json.dumps(p or {}))
        return True, json.loads(out)
    except RuntimeError as e:
        return False, str(e)


def bal(uid):
    b = call(uid, "app_bootstrap")[1]["balances"]
    ids = [str(p["id"]) for p in call(uid, "app_bootstrap")[1]["products"][:3]]
    return {loc: [b[i][loc] for i in ids] for loc in ("PRODUCTION", "MINI", "SHOP")}


def mv(uid, typ, items, note="", rid=None, offline=False, saved_at=None):
    p = {"request_id": rid or str(uuid.uuid4()), "type": typ, "items": items, "note": note, "offline": offline}
    if saved_at:
        p["saved_at"] = saved_at
    return call(uid, "post_movement", p)


def main():
    fresh_db()
    print("── Sign-ups and roles")
    admin = signup("owner", "Owner Admin")
    store = signup("store1", "Kamal Perera")
    store2 = signup("store2", "Sunil Jayasinghe")
    mgr = signup("manager1", "Nimal Silva")
    roles = {r["username"]: r["role"] for r in call(admin, "admin_list_staff")[1]}
    check("First sign-up becomes ADMIN, others wait as PENDING",
          roles == {"owner": "ADMIN", "store1": "PENDING", "store2": "PENDING", "manager1": "PENDING"}, roles)
    ok, r = mv(store, "PRODUCTION", [{"barcode": "NM1001", "qty": 1}])
    check("PENDING user cannot post stock", not ok, r)
    ok, r = call(store, "admin_list_staff")
    check("Non-admin cannot list staff", not ok, r)
    for uid, role in ((store, "STOREKEEPER"), (store2, "STOREKEEPER"), (mgr, "MANAGER")):
        call(admin, "admin_update_staff", {"user_id": uid, "role": role})
    ok, r = call(admin, "admin_update_staff", {"user_id": admin, "role": "MANAGER"})
    check("Admin cannot remove own admin role", not ok, r)

    print("── Anonymous / direct table access is blocked")
    try:
        psql(DB, "begin; set local role anon; select public.app_bootstrap('{}'::jsonb); commit;")
        check("Signed-out caller blocked", False)
    except RuntimeError as e:
        check("Signed-out caller blocked", "permission denied" in str(e), e)
    try:
        psql(DB, "begin; set local role authenticated; select * from nm.stock; commit;")
        check("Phones cannot read/write tables directly", False)
    except RuntimeError as e:
        check("Phones cannot read/write tables directly", "permission denied" in str(e), e)

    print("── First demo: 100 each → transfer 25/50/10 → manager takes 10 each")
    boot = call(store, "app_bootstrap")[1]
    names = [p["name_en"] for p in boot["products"]]
    check("Sample products in order Boruwa, Rusk, Layer Thara", names == ["Boruwa", "Rusk", "Layer Thara"], names)
    for bc in ("NM1001", "NM1002", "NM1003"):
        ok, r = mv(store, "PRODUCTION", [{"barcode": bc, "qty": 100}])
    check("Production intake posted with Sri Lanka time + user",
          ok and r["status"] == "POSTED" and r["movement"]["user_name"] == "Kamal Perera", r["movement"]["saved_at_lk"])
    ok, r = mv(store, "TRANSFER", [{"barcode": "NM1001", "qty": 25}, {"barcode": "NM1002", "qty": 50}, {"barcode": "NM1003", "qty": 10}])
    check("One transfer with 3 lines", ok and r["status"] == "POSTED" and [i["qty"] for i in r["movement"]["items"]] == [25, 50, 10])
    note = "Counted at Mini Store for evening counter"
    ok, r = mv(mgr, "COLLECTION", [{"barcode": b, "qty": 10} for b in ("NM1001", "NM1002", "NM1003")], note=note)
    check("Collection shows manager name and note", ok and r["movement"]["user_name"] == "Nimal Silva" and r["movement"]["note"] == note)
    b = bal(admin)
    check("Balances 75,50,90 / 15,40,0 / 10,10,10",
          b == {"PRODUCTION": [75, 50, 90], "MINI": [15, 40, 0], "SHOP": [10, 10, 10]}, b)

    print("── Rules")
    ok, r = mv(mgr, "COLLECTION", [{"barcode": "NM1001", "qty": 1}], note="")
    check("Collection without note refused", not ok, r)
    ok, r = mv(mgr, "TRANSFER", [{"barcode": "NM1001", "qty": 1}])
    check("Manager cannot transfer", not ok, r)
    ok, r = mv(store, "COLLECTION", [{"barcode": "NM1001", "qty": 1}], note="x")
    check("Storekeeper cannot collect", not ok, r)
    ok, r = mv(store, "TRANSFER", [{"barcode": "NM1001", "qty": -3}])
    check("Negative quantity refused", not ok, r)

    print("── Overdraw (live save): nothing stored")
    ok, r = mv(mgr, "COLLECTION", [{"barcode": "NM1003", "qty": 1}], note="try")
    check("Taking Layer Thara from empty Mini Store is REJECTED", ok and r["status"] == "REJECTED", r.get("shortages"))
    ok, r = mv(store, "TRANSFER", [{"barcode": "NM1001", "qty": 40}, {"barcode": "NM1001", "qty": 40}])
    check("Two scans of the same product are added (80 > 75) and rejected", ok and r["status"] == "REJECTED")
    check("Balances unchanged", bal(admin) == b)

    print("── Duplicate saves")
    rid = str(uuid.uuid4())
    ok1, r1 = mv(store, "TRANSFER", [{"barcode": "NM1002", "qty": 5}], rid=rid)
    ok2, r2 = mv(store, "TRANSFER", [{"barcode": "NM1002", "qty": 5}], rid=rid)
    check("Same entry sent twice is counted once", r1["status"] == "POSTED" and r2["duplicate"] is True)
    ok, r = mv(store2, "TRANSFER", [{"barcode": "NM1002", "qty": 5}], rid=rid)
    check("Another user re-using the entry ID is refused", not ok, r)
    rid = str(uuid.uuid4())
    with ThreadPoolExecutor(6) as ex:
        res = list(ex.map(lambda _: mv(store, "TRANSFER", [{"barcode": "NM1002", "qty": 5}], rid=rid), range(6)))
    posted = sum(1 for ok, r in res if ok and not r["duplicate"])
    check("6 simultaneous retries of one entry → posted exactly once", posted == 1, f"{posted} posted")
    b = bal(admin)
    check("Rusk moved only 10 in total (Production 40, Mini 50)", b["PRODUCTION"][1] == 40 and b["MINI"][1] == 50, b)

    print("── Two phones race for the same Mini Store stock (live)")
    # Mini has 15 Boruwa. Manager on two phones both try to take 10 at the same instant.
    with ThreadPoolExecutor(2) as ex:
        res = list(ex.map(lambda _: mv(mgr, "COLLECTION", [{"barcode": "NM1001", "qty": 10}], note="race"), range(2)))
    sts = sorted(r["status"] for ok, r in res)
    check("Exactly one succeeds, the other is REJECTED", sts == ["POSTED", "REJECTED"], sts)
    check("Mini Store Boruwa = 5, never negative", bal(admin)["MINI"][0] == 5)

    print("── Offline entry, stock already used elsewhere → flagged for review")
    # store1 saved a transfer of 30 Boruwa while offline (Production had 75). Meanwhile store2 transfers 60 online.
    ok, r = mv(store2, "TRANSFER", [{"barcode": "NM1001", "qty": 60}])
    check("store2 transfer 60 Boruwa posted", r["status"] == "POSTED")
    before = bal(admin)
    ok, r = mv(store, "TRANSFER", [{"barcode": "NM1001", "qty": 30}], offline=True, saved_at="2026-11-30T05:00:00Z")
    check("Offline entry that no longer fits is stored as REVIEW", ok and r["status"] == "REVIEW", r["movement"]["review_reason"])
    check("Review entry did NOT change balances", bal(admin) == before)
    check("Offline entry keeps the time it was saved on the phone (10:30 LK)",
          r["movement"]["saved_at_lk"] == "2026-11-30 10:30:00", r["movement"]["saved_at_lk"])
    rid_review = r["movement"]["request_id"]
    ok, r2 = mv(store, "TRANSFER", [{"barcode": "NM1001", "qty": 30}], offline=True, rid=rid_review)
    check("Retrying the review entry does not create a second one", r2["duplicate"] and r2["status"] == "REVIEW")
    mid = r["movement"]["id"]
    ok, r = call(store, "resolve_review", {"movement_id": mid, "action": "POST"})
    check("Only Admin can resolve reviews", not ok, r)
    ok, r = call(admin, "resolve_review", {"movement_id": mid, "action": "POST"})
    check("Admin cannot post more than available (30 > 15)", ok and r["status"] == "REJECTED")
    ok, r = call(admin, "resolve_review", {"movement_id": mid, "action": "POST",
                                           "items": [{"product_id": r["shortages"][0]["product_id"], "qty": 15}]})
    check("Admin posts the 15 that exist", ok and r["status"] == "POSTED" and r["movement"]["resolved_by_name"] == "Owner Admin")
    b = bal(admin)
    check("Production Boruwa 0, Mini 80 (5 + 60 + 15)", b["PRODUCTION"][0] == 0 and b["MINI"][0] == 80, b)
    ok, r = mv(store, "PRODUCTION", [{"barcode": "NM1001", "qty": 1}], offline=True)  # offline but fits → posts normally
    check("Offline entry that fits posts normally", r["status"] == "POSTED")

    print("── Admin: products & report")
    ok, r = call(admin, "admin_save_product", {"barcode": "NM1004", "name_en": "Fish Bun", "name_si": "මාළු බනිස්"})
    check("Admin adds product with Sinhala/English names", ok and any(p["barcode"] == "NM1004" for p in r["products"]))
    ok, r = call(admin, "admin_save_product", {"barcode": "NM1001", "name_en": "Dup", "name_si": "x"})
    check("Duplicate barcode refused", not ok, r)
    ok, rep = call(admin, "report", {"from": "2020-01-01", "to": "2099-12-31"})
    p0 = rep["products"][0]
    check("Report totals Boruwa: produced 101, transferred 100, collected 20",
          (p0["produced"], p0["transferred"], p0["collected"]) == (101, 100, 20), (p0["produced"], p0["transferred"], p0["collected"]))
    check("Report end balances = live balances", all(p["balance_end"] == p["balance_now"] for p in rep["products"]))
    m = rep["movements"][-1]
    check("Every movement has product, qty, from, to, user, note, LK time",
          all(k in m for k in ("items", "from", "to", "user_name", "note", "saved_at_lk")) and m["items"][0]["qty"] > 0)
    ok, rep2 = call(admin, "report", {"from": "2026-11-30", "to": "2026-11-30"})
    check("Date filter: the offline entry saved 30 Nov 10:30 LK is in that day's report",
          any(x["request_id"] == rid_review for x in rep2["movements"]))
    ok, rep3 = call(admin, "report", {"from": "2020-01-01", "to": "2020-01-02"})
    check("Date filter excludes other days", ok and rep3["movements"] == [])
    ok, r = call(admin, "admin_set_password", {"user_id": store, "password": "newpass99"})
    pw_ok = psql(DB, "select count(*) from auth.users where id = :'u' and encrypted_password = extensions.crypt('newpass99', encrypted_password);", u=store)
    check("Admin can set a staff password", ok and pw_ok == "1")
    call(admin, "admin_update_staff", {"user_id": store2, "active": False})
    ok, r = mv(store2, "TRANSFER", [{"barcode": "NM1002", "qty": 1}])
    check("Switched-off staff cannot post", not ok, r)

    print(f"\nDatabase tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


if __name__ == "__main__":
    main()
