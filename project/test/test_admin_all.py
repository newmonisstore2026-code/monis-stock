#!/usr/bin/env python3
"""Update 7 tests: the Admin can do every job, and the Admin creates staff sign-ins with a role."""
import asyncio, os, re, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8777, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def stock(code, bc):
    return int(M.psql(DB, f"select coalesce((select qty from nm.stock s join nm.products p on p.id=s.product_id join nm.locations l on l.id=s.location_id where l.code='{code}' and p.barcode='{bc}'),0);"))


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": items, **kw})


def db_tests(adm, st, mgr, cas):
    print("── Database rules")
    ok, r = mv(adm, "PRODUCTION", [{"barcode": "NM1001", "qty": 100}])
    check("Admin records production", ok and r["status"] == "POSTED" and stock("PRODUCTION", "NM1001") == 100, r if not ok else "")
    ok, r = mv(cas, "PRODUCTION", [{"barcode": "NM1001", "qty": 1}])
    check("Cashier still cannot record production", not ok and "FORBIDDEN" in r, r)
    ok, r = mv(mgr, "PRODUCTION", [{"barcode": "NM1001", "qty": 1}])
    check("Manager still cannot record production", not ok and "FORBIDDEN" in r, r)
    ok, r = call(adm, "save_branch", {"name_en": "Welipenna", "name_si": "වැලිපැන්න"})
    wel = next(b for b in r["branches"] if b["name_en"] == "Welipenna")["code"]
    return wel


async def ui_tests(wel):
    print("── Phones (headless Chrome)")
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user, pw="pw123456"):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: print("   [JS error]", e))
            await pg.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", pw)
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
            return ctx, pg

        actx, ap = await phone("owner")
        home = await ap.inner_text("#app")
        check("Admin home has every job + app version",
              all(x in home for x in ("Production intake", "Send to Mini Store", "Send to Branch (bill)", "Send directly to Main Shop",
                                      "Collect for Main Shop", "Receive delivery", "Bills dashboard", "Staff sign-ins", "Daily production report", "App version 2.")))
        # Admin creates a staff sign-in
        await ap.goto(BASE + "#admin-staff"); await ap.wait_for_selector("#ns")
        await ap.fill("#ns input[name=n]", "Kamal Perera"); await ap.fill("#ns input[name=u]", "kamal")
        await ap.fill("#ns input[name=p]", "kamal123"); await ap.select_option("#ns select[name=r]", "STOREKEEPER")
        await ap.click("#nsBtn"); await ap.wait_for_selector("text=@kamal")
        role = M.psql(DB, "select role from nm.staff where username='kamal';")
        check("Admin creates 'kamal' as Storekeeper in one step", role == "STOREKEEPER", role)
        await ap.goto(BASE + "#home"); await ap.wait_for_timeout(600)
        check("Admin is still signed in after creating staff", await ap.is_visible("text=Hello, Thilina"))
        await ap.goto(BASE + "#admin-staff"); await ap.wait_for_selector("#ns")
        await ap.fill("#ns input[name=n]", "X"); await ap.fill("#ns input[name=u]", "kamal"); await ap.fill("#ns input[name=p]", "abcdef")
        await ap.click("#nsBtn"); await ap.wait_for_timeout(800)
        check("Same username cannot be created twice", "taken" in (await ap.inner_text("body")).lower())
        kctx, kp = await phone("kamal", "kamal123")
        check("New staff member signs in with that username and password and sees Storekeeper jobs", await kp.is_visible("text=Production intake"))
        await kctx.close()

        # Admin does the jobs: production intake, Mini Store bill with tokens, Shop -> branch bill, receive
        await ap.goto(BASE + "#home"); await ap.click("text=Production intake"); await ap.wait_for_selector("#pick")
        check("Production intake has a 'choose the item' list", await ap.locator("#pick option").count() >= 4)
        await ap.select_option("#pick", "NM1002")
        await ap.fill("#qty", "80"); await ap.click("#add")
        check("Production needs a batch number", "batch number" in await ap.inner_text("#qerr"))
        check("No rack size asked at production", await ap.locator("#bRack").count() == 0)
        await ap.fill("#bBatch", "rk-1212"); await ap.fill("#bMfd", "2026-12-12"); await ap.fill("#bExp", "2099-12-26"); await ap.fill("#bPack", "8"); await ap.fill("#bBy", "Kamal"); await ap.click("#add")
        await ap.fill("#code", "NM1003"); await ap.press("#code", "Enter")
        await ap.fill("#bBatch", "LT-1212"); await ap.fill("#bMfd", "2026-12-12"); await ap.fill("#bExp", "2099-12-19"); await ap.fill("#qty", "60"); await ap.fill("#bPack", "6"); await ap.click("#add")
        await ap.click("#save"); await ap.click("#save"); await ap.wait_for_selector("#lastEntry .entry")
        card = await ap.inner_text("#lastEntry .entry")
        check("Admin production intake synced with batch, MFD, EXP", "Synced" in card and "RK-1212" in card and "2099-12-26" in card and stock("PRODUCTION", "NM1002") == 80, card[:160])
        bts = M.psql(DB, "select string_agg(batch_no||':'||mfd||':'||exp||':'||coalesce(rack_size::text,'-'), ',' order by batch_no) from nm.movement_batches;")
        check("Batches saved on the server (no rack size for production)", bts == "LT-1212:2026-12-12:2099-12-19:-,RK-1212:2026-12-12:2099-12-26:-", bts)
        await ap.goto(BASE + "#move-TRANSFER"); await ap.wait_for_selector("#code")
        await ap.fill("#code", "NM1002"); await ap.press("#code", "Enter")
        await ap.click("[data-bn='RK-1212']")
        check("Mini Store: tapping today's batch fills batch, MFD and EXP",
              await ap.input_value("#bBatch") == "RK-1212" and await ap.input_value("#bMfd") == "2026-12-12" and await ap.input_value("#bExp") == "2099-12-26")
        await ap.fill("#bRack", "25"); await ap.fill("#qty", "60"); await ap.click("#add")
        await ap.click("#save"); await ap.click("#save"); await ap.wait_for_selector("#lastEntry .entry")
        card = await ap.inner_text("#lastEntry .entry")
        check("Admin makes a Mini Store bill (MS…)", bool(re.search(r"MS\d{6}-", card)) and "Synced" in card, card[:100])
        await ap.click("#lastEntry [data-act=print]")
        check("Admin prints bill + 3 rack tokens (25 + 25 + 10)", await ap.locator("#printArea .tk").count() == 3 and "(Owner / Admin)" in await ap.inner_text("#printArea"))
        # Admin: Shop -> branch needs Shop stock, so collect first
        await ap.goto(BASE + "#move-COLLECTION"); await ap.wait_for_selector("#code")
        await ap.fill("#code", "NM1002"); await ap.press("#code", "Enter"); await ap.fill("#qty", "20"); await ap.click("#add")
        await ap.fill("#note", "test"); await ap.click("#save"); await ap.click("#save"); await ap.wait_for_selector("#lastEntry .entry")
        await ap.goto(BASE + "#branchbill"); await ap.wait_for_selector("#bbSrc")
        src = await ap.inner_text("#bbSrc")
        check("Admin can send from Production Store, Mini Store or Shop", all(x in src for x in ("Production", "Mini Store", "Shop")))
        await ap.click("#bbSrc [data-src=SHOP]")
        await ap.select_option("#bbBranch", wel); await ap.fill("#bbDriver", "Sunil")
        await ap.fill("#code", "NM1002"); await ap.press("#code", "Enter"); await ap.fill("#bbRows input[data-i='0']", "8")
        await ap.click("#save"); await ap.click("#save"); await ap.wait_for_selector("#lastEntry .entry")
        bill = re.search(r"BR\d{6}-[A-Z0-9]{4}", await ap.inner_text("#lastEntry .entry")).group(0)
        check("Admin makes Shop → Welipenna bill", stock("SHOP", "NM1002") == 12 and stock("TRANSIT", "NM1002") == 8)
        await ap.goto(BASE + "#receive"); await ap.wait_for_selector("#code")
        await ap.fill("#code", bill); await ap.press("#code", "Enter"); await ap.wait_for_selector("#dnBox input[data-pid]")
        await ap.fill("#dnBox input[data-pid]", "8"); await ap.fill("#rcvBy", "Thilina")
        await ap.click("#rcvSave"); await ap.click("#rcvSave"); await ap.wait_for_selector("#dnBox .entry")
        check("Admin can receive (confirm) a bill", stock(wel, "NM1002") == 8)
        await ap.goto(BASE + "#admin-bills"); await ap.wait_for_selector("[data-bill]")
        check("Admin's bills show on the dashboard", await ap.locator("[data-bill]").count() == 2)
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")):
        call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for _ in range(2):
        M.psql(DB, open(os.path.join(HERE, "..", "update_7_admin_does_all.sql")).read())
    wel = db_tests(adm, st, mgr, cas)
    asyncio.run(ui_tests(wel))
    print(f"\nAdmin tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
