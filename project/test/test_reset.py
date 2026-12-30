#!/usr/bin/env python3
"""Update 10 tests: Admin master reset clears trial stock data, keeps items/places/staff; old phone entries are not counted."""
import asyncio, os, sys, uuid, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8779, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql):
    return M.psql(DB, sql)


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": items, **kw})


def db_tests(adm, st, mgr):
    print("── Database rules")
    _, r = call(adm, "save_branch", {"name_en": "Welipenna", "name_si": "වැලිපැන්න"}); wel = next(b for b in r["branches"] if b["name_en"] == "Welipenna")["code"]
    call(st, "save_preset", {"name": "Daily", "product_ids": [1, 2]})
    mv(st, "PRODUCTION", [{"barcode": "NM1001", "qty": 100}, {"barcode": "NM1002", "qty": 50}])
    mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 20}], bill_no="MS261212-RRRR",
       batches=[{"product_id": 1, "batch_no": "B1", "mfd": "2026-12-12", "exp": "2026-12-20", "rack_size": 10}])
    mv(st, "DISPATCH", [{"barcode": "NM1002", "qty": 5}], destination=wel, driver="S", bill_no="BR261212-RRRR")
    before = (q("select count(*) from nm.products"), q("select count(*) from nm.locations"), q("select count(*) from nm.staff"), q("select count(*) from nm.presets"))
    check("Trial data exists before reset", int(q("select count(*) from nm.movements")) == 3 and int(q("select sum(qty) from nm.stock")) == 150)
    ok, r = call(mgr, "admin_master_reset", {"confirm": "RESET"})
    check("Manager cannot reset", not ok and "FORBIDDEN" in r, r)
    ok, r = call(adm, "admin_master_reset", {"confirm": "reset please"})
    check("Reset refused without typing RESET", not ok and "Type RESET" in r, r)
    old_saved = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=2)).isoformat()
    ok, r = call(adm, "admin_master_reset", {"confirm": "RESET"})
    check("Admin master reset works and reports what was cleared", ok and r["reset"]["movements_removed"] == 3 and r["reset"]["pieces_removed"] == 150 and r["reset_at"], r.get("reset") if ok else r)
    check("All entries and stock cleared", q("select count(*) from nm.movements") == "0" and q("select count(*) from nm.stock") == "0"
          and q("select count(*) from nm.movement_items") == "0" and q("select count(*) from nm.movement_batches") == "0")
    after = (q("select count(*) from nm.products"), q("select count(*) from nm.locations"), q("select count(*) from nm.staff"), q("select count(*) from nm.presets"))
    check("Items, places, staff and presets kept", before == after, (before, after))
    check("Rack size kept", q("select rack_size from nm.products where barcode='NM1001'") == "10")
    check("Reset is logged with the Admin's name", q("select by_name||':'||movements_removed from nm.resets") == "Thilina:3")
    ok, r = call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "PRODUCTION", "items": [{"barcode": "NM1001", "qty": 7}], "saved_at": old_saved, "offline": True})
    check("An entry saved on a phone before the reset is not counted", not ok and "before the Admin" in r, r)
    ok, r = mv(st, "PRODUCTION", [{"barcode": "NM1001", "qty": 30}])
    check("New entries after the reset work normally", ok and q("select qty from nm.stock where location_id=1 and product_id=1") == "30")


async def ui_tests():
    print("── Phones (headless Chrome)")
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: print("   [JS error]", e))
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
            return ctx, pg

        sctx, sp = await phone("stores")
        # an entry left pending on the storekeeper's phone (offline) before the reset
        await sctx.set_offline(True)
        await sp.goto(BASE + "#move-PRODUCTION"); await sp.wait_for_selector("#pick")
        await sp.select_option("#pick", "NM1002"); await sp.fill("#bBatch", "OLD"); await sp.fill("#bExp", "2099-01-01"); await sp.fill("#qty", "9"); await sp.fill("#bPack", "3"); await sp.fill("#bBy", "Kamal"); await sp.click("#add")
        await sp.click("#save"); await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry")
        check("Storekeeper has a pending entry on the phone", "Pending" in await sp.inner_text("#lastEntry .entry"))

        actx, ap = await phone("owner")
        await ap.goto(BASE + "#admin-reset"); await ap.wait_for_selector("#rsTxt")
        check("Admin has a Reset tab with a clear warning", "Keeps" in await ap.inner_text("#pane") and await ap.is_disabled("#rsBtn"))
        await ap.fill("#rsTxt", "RESE")
        check("Button stays off until RESET is typed", await ap.is_disabled("#rsBtn"))
        await ap.fill("#rsTxt", "RESET"); await ap.click("#rsBtn"); await ap.wait_for_selector("text=Reset done")
        check("Admin resets from the phone", q("select count(*) from nm.movements") == "0" and q("select count(*) from nm.resets") == "2")
        await ap.screenshot(path=f"{HERE}/screens/40_master_reset_done.png", full_page=True)
        await ap.goto(BASE + "#home"); await ap.wait_for_selector("text=Hello")
        check("Home balances are all zero after reset", "30" not in await ap.inner_text("#app table"))

        await sctx.set_offline(False)
        await sp.goto(BASE + "#entries"); await sp.wait_for_timeout(500); await sp.click("#syncNow"); await sp.wait_for_timeout(3000)
        await sp.goto(BASE + "#entries"); await sp.wait_for_timeout(800)
        txt = await sp.inner_text("#app")
        check("Old pending entry on the phone is not counted after the reset", q("select count(*) from nm.movements") == "0", txt[:200])
        check("…and the phone clears it", "0 pending" in txt, txt[:160])
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER")):
        call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for _ in range(2):
        M.psql(DB, open(os.path.join(HERE, "..", "update_10_master_reset.sql")).read())
    db_tests(adm, st, mgr)
    asyncio.run(ui_tests())
    print(f"\nReset tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
