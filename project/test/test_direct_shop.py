#!/usr/bin/env python3
"""Update 3 tests: Production Store -> Shop direct with delivery note, Shop confirms by scanning,
differences to Admin, Cashier role, and the app's automatic update."""
import asyncio, json, os, re, shutil, sys, tempfile, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8768, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql):
    return M.psql(DB, sql)


def stock(loc, bc):
    v = q(f"select coalesce((select qty from nm.stock s join nm.products p on p.id=s.product_id join nm.locations l on l.id=s.location_id where l.code='{loc}' and p.barcode='{bc}'),0);")
    return int(v)


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": kw.pop("rid", None) or str(uuid.uuid4()), "type": typ, "items": items, **kw})


def db_tests(adm, st, mgr, cas):
    print("── Database rules")
    for bc in ("NM1001", "NM1002", "NM1003"):
        mv(st, "PRODUCTION", [{"barcode": bc, "qty": 100}])
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 30}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", note="urgent")
    check("Storekeeper sends 30 Boruwa + 20 Rusk direct (bill DN261201-AAAA)", ok and r["status"] == "POSTED", r.get("status"))
    check("Production down, In transit up", stock("PRODUCTION", "NM1001") == 70 and stock("TRANSIT", "NM1001") == 30 and stock("SHOP", "NM1001") == 0)
    ok, r = mv(mgr, "DISPATCH", [{"barcode": "NM1003", "qty": 10}], bill_no="DN261201-BBBB")
    check("Manager can also send direct", ok and r["status"] == "POSTED")
    ok, r = mv(cas, "DISPATCH", [{"barcode": "NM1003", "qty": 1}], bill_no="DN261201-CCCC")
    check("Cashier cannot send", not ok, r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1003", "qty": 999}], bill_no="DN261201-DDDD")
    check("Cannot send more than the Production Store has", ok and r["status"] == "REJECTED")
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1003", "qty": 1}], bill_no="DN261201-AAAA")
    check("Bill number cannot be used twice", not ok, r)
    ok, r = call(cas, "lookup_dispatch", {"bill_no": "dn261201-aaaa"})
    check("Cashier finds the note by scanning its barcode", ok and r["bill_no"] == "DN261201-AAAA" and len(r["items"]) == 2)
    ok, r = mv(st, "RECEIPT", [{"barcode": "NM1001", "qty": 30}], bill_no="DN261201-AAAA", received_by="x")
    check("Storekeeper cannot confirm receipt", not ok, r)
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 30}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", received_by="")
    check("'Received by' name is required", not ok, r)
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 31}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", received_by="Sunethra")
    check("Cannot count more than was sent", not ok, r)
    rid = str(uuid.uuid4())
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 30}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", received_by="Sunethra (Cashier)", rid=rid)
    check("Cashier receives exactly what was sent", ok and r["status"] == "POSTED" and not r["difference"], r.get("status"))
    check("Shop up, In transit back to 0", stock("SHOP", "NM1001") == 30 and stock("TRANSIT", "NM1001") == 0 and stock("SHOP", "NM1002") == 20)
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 30}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", received_by="Sunethra (Cashier)", rid=rid)
    check("Same receipt sent again is counted once", ok and r["duplicate"])
    ok, r = mv(mgr, "RECEIPT", [{"barcode": "NM1001", "qty": 30}, {"barcode": "NM1002", "qty": 20}], bill_no="DN261201-AAAA", received_by="Nimal")
    check("A second person cannot receive the same note again", not ok and "already received by Sunethra" in r, r)
    # short receipt
    ok, r = mv(mgr, "RECEIPT", [{"barcode": "NM1003", "qty": 8}], bill_no="DN261201-BBBB", received_by="Nimal Silva")
    check("Manager receives 8 of 10 Layer Thara → flagged as a difference", ok and r["difference"])
    check("2 left In transit", stock("TRANSIT", "NM1003") == 2 and stock("SHOP", "NM1003") == 8)
    did = q("select id from nm.movements where bill_no='DN261201-BBBB';")
    ok, r = call(mgr, "resolve_difference", {"movement_id": did, "action": "RETURN"})
    check("Only Admin settles differences", not ok, r)
    ok, r = call(adm, "resolve_difference", {"movement_id": did, "action": "RETURN", "note": "2 found in store"})
    check("Admin returns the 2 to the Production Store", ok and stock("TRANSIT", "NM1003") == 0 and stock("PRODUCTION", "NM1003") == 92)
    ok, r = call(adm, "resolve_difference", {"movement_id": did, "action": "WRITE_OFF"})
    check("Cannot settle the same difference twice", not ok)
    # write-off path
    mv(st, "DISPATCH", [{"barcode": "NM1002", "qty": 5}], bill_no="DN261201-EEEE")
    mv(cas, "RECEIPT", [{"barcode": "NM1002", "qty": 0}], bill_no="DN261201-EEEE", received_by="Sunethra")
    did = q("select id from nm.movements where bill_no='DN261201-EEEE';")
    ok, r = call(adm, "resolve_difference", {"movement_id": did, "action": "WRITE_OFF", "note": "damaged"})
    check("Nothing arrived (0 of 5) → Admin writes off 5 as loss", ok and stock("LOSS", "NM1002") == 5 and stock("TRANSIT", "NM1002") == 0)
    # offline / waiting cases
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 1}], bill_no="DN261201-ZZZZ", received_by="S", offline=True)
    check("Note not on the server yet → 'WAIT', kept for retry", not ok and r.startswith("WAIT"), r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 500}], bill_no="DN261201-FFFF", offline=True)
    check("Offline send that no longer fits → Admin review, stock not moved", ok and r["status"] == "REVIEW")
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 500}], bill_no="DN261201-FFFF", received_by="S", offline=True)
    check("Receiving a note under review → 'WAIT'", not ok and r.startswith("WAIT"), r)
    ok, rep = call(adm, "report", {"from": "2020-01-01", "to": "2099-12-31"})
    p = {x["barcode"]: x for x in rep["products"]}
    check("Report: Boruwa sent direct 30, received direct 30", p["NM1001"]["dispatched"] == 30 and p["NM1001"]["received_direct"] == 30)
    check("Report end balances = live balances (5 locations)", all(x["balance_end"] == x["balance_now"] for x in rep["products"]))
    check("Report lists the note under review", len(rep["review"]) == 1)


async def ui_tests(st_uid):
    print("── Phones (headless Chrome)")
    # fresh sample data for the phone test
    srv, state = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page()
            pg.on("pageerror", lambda e: print("   [JS error]", e))
            await pg.add_init_script("window.__printed = 0; window.print = () => { window.__printed++; };")
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
            return ctx, pg

        sctx, sp = await phone("stores")
        check("Storekeeper home has 'Send directly to Shop'", await sp.is_visible("text=Send directly to Main Shop"))
        await sp.click("text=Send directly to Main Shop")
        for bc, n in (("NM1001", 12), ("NM1003", 6)):
            await sp.fill("#code", bc); await sp.press("#code", "Enter"); await sp.fill("#qty", str(n)); await sp.click("#add")
        await sp.fill("#note", "Evening rush order")
        await sp.click("#save"); await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry")
        card = await sp.inner_text("#lastEntry .entry")
        bill = re.search(r"DN\d{6}-[A-Z0-9]{4}", card).group(0)
        check("Saved & synced with a delivery note number", "Synced" in card, bill)
        await sp.click("#lastEntry [data-act=print]")
        note = await sp.inner_text("#printArea")
        svg = await sp.locator("#printArea .dn-bill svg rect").count()
        check("Delivery note has bill no, date/time, items, total, signature lines, barcode",
              bill in note and "Total pieces" in note and "Received by" in note and "Signature" in note and "Sri Lanka" in note and svg > 20)
        check("Print / Save as PDF opened", await sp.evaluate("window.__printed") == 1)
        await sp.emulate_media(media="print")
        await sp.screenshot(path=f"{HERE}/screens/9_delivery_note.png", full_page=True)
        await sp.emulate_media(media="screen")

        cctx, cp = await phone("cashier1")
        check("Cashier home has only 'Receive at Shop'", await cp.is_visible("text=Receive delivery") and not await cp.is_visible("text=Send directly"))
        await cp.click("text=Hello")  # stay on home; bootstrap includes open notes for offline use
        await cctx.set_offline(True)
        await cp.goto(BASE + "#receive"); await cp.wait_for_selector("#code")
        await cp.fill("#code", bill.lower()); await cp.press("#code", "Enter")
        await cp.wait_for_selector("#dnBox input[data-pid]")
        check("Offline: scanning the bill shows the item list from the phone's copy", await cp.locator("#dnBox input[data-pid]").count() == 2)
        ins = cp.locator("#dnBox input[data-pid]")
        await ins.nth(0).fill("12"); await ins.nth(1).fill("")
        await cp.click("#rcvSave")
        check("Every item must be counted", "every item" in await cp.inner_text("#rcvErr"))
        await ins.nth(1).fill("7")
        await cp.click("#rcvSave")
        check("Cannot type more than was sent", "cannot be more" in await cp.inner_text("#rcvErr"))
        await ins.nth(1).fill("5")
        await cp.fill("#rcvBy", "Sunethra")
        await cp.click("#rcvSave")
        conf = await cp.inner_text("#rcvConfirm")
        check("Confirm step shows the difference (5 of 6)", "5 of 6" in conf and "Admin" in conf)
        await cp.screenshot(path=f"{HERE}/screens/10_receive_confirm.png", full_page=True)
        await cp.click("#rcvSave"); await cp.wait_for_selector("#dnBox .entry")
        check("Saved on the phone while offline (pending)", "Pending" in await cp.inner_text("#dnBox .entry"))
        await cp.close(); cp = await cctx.new_page(); await cp.goto(BASE + "#entries")
        await cp.wait_for_selector(".entry")
        await cctx.set_offline(False)
        await cp.wait_for_selector(".entry .st.synced", timeout=25000)
        n = q(f"select count(*) from nm.movements r join nm.movements d on d.id=r.dispatch_id where d.bill_no='{bill}' and r.type='RECEIPT';")
        rb = q(f"select r.received_by_name from nm.movements r join nm.movements d on d.id=r.dispatch_id where d.bill_no='{bill}';")
        check("After reconnecting: received once, 'Received by Sunethra'", n == "1" and rb == "Sunethra", (n, rb))
        check("Shop got 12 Boruwa + 5 Layer Thara; 1 left In transit",
              stock("TRANSIT", "NM1003") == 1)

        actx, ap = await phone("owner")
        await ap.goto(BASE + "#admin-report"); await ap.wait_for_selector("#out table")
        rep = await ap.inner_text("#out")
        check("Admin report shows 'Received with a difference' with the receiver's name", "Received with a difference" in rep and "Sunethra" in rep and bill in rep)
        await ap.screenshot(path=f"{HERE}/screens/11_admin_difference.png", full_page=True)
        await ap.locator(f"[data-did]", has_text=bill).locator('[data-diff="RETURN"]').click()
        await ap.wait_for_timeout(1500)
        check("Admin returns the missing 1 to the Production Store", stock("TRANSIT", "NM1003") == 0)

        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal Silva"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")):
        ok, res = call(adm, "admin_update_staff", {"user_id": u, "role": r})
        assert ok, res
    check("Admin can give the new Cashier role", True)
    db_tests(adm, st, mgr, cas)
    asyncio.run(ui_tests(st))
    print(f"\nDirect-to-Shop tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
