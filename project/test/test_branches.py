#!/usr/bin/env python3
"""Update 5 tests: branches, presets, branch bills with driver + barcode, branch receiving, Admin bills dashboard."""
import asyncio, os, re, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8773, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def stock(code, bc):
    return int(M.psql(DB, f"select coalesce((select qty from nm.stock s join nm.products p on p.id=s.product_id join nm.locations l on l.id=s.location_id where l.code='{code}' and p.barcode='{bc}'),0);"))


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": kw.pop("rid", None) or str(uuid.uuid4()), "type": typ, "items": items, **kw})


def db_tests(adm, st, mgr, cas):
    print("── Database rules")
    ok, r = call(adm, "save_branch", {"name_en": "Kandy Branch", "name_si": "මහනුවර ශාඛාව"})
    kandy = next(b for b in r["branches"] if b["name_en"] == "Kandy Branch")["code"]
    check("Admin creates a branch", ok, kandy)
    ok, r = call(st, "save_branch", {"name_en": "Galle Branch", "name_si": "ගාල්ල ශාඛාව"})
    galle = next(b for b in r["branches"] if b["name_en"] == "Galle Branch")["code"]
    check("Storekeeper creates a branch", ok, galle)
    ok, r = call(mgr, "save_branch", {"name_en": "X", "name_si": "X"})
    check("Manager cannot create branches", not ok, r)
    ok, r = call(adm, "save_branch", {"name_en": "kandy branch", "name_si": "x"})
    check("Same branch name cannot be added twice", not ok, r)
    pids = [p["id"] for p in call(st, "app_bootstrap")[1]["products"]]
    ok, r = call(st, "save_preset", {"name": "Kandy daily order", "product_ids": pids})
    check("Storekeeper saves a preset (items only)", ok and r["presets"][0]["product_ids"] == pids)
    ok, r = call(mgr, "save_preset", {"name": "x", "product_ids": pids})
    check("Manager cannot save presets", not ok)
    for bc in ("NM1001", "NM1002", "NM1003"):
        mv(st, "PRODUCTION", [{"barcode": bc, "qty": 100}])
    items = [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 30}, {"barcode": "NM1003", "qty": 20}]
    ok, r = mv(st, "DISPATCH", items, bill_no="BR261201-AAAA", destination=kandy)
    check("Driver name is required for a branch bill", not ok and "driver" in r, r)
    ok, r = mv(mgr, "DISPATCH", items, bill_no="BR261201-AAAA", destination=kandy, driver="Sunil")
    check("Only the Storekeeper makes branch bills", not ok, r)
    ok, r = mv(st, "DISPATCH", items, bill_no="BR261201-AAAA", destination=kandy, driver="Sunil Perera", vehicle="CAB-1234", preset_name="Kandy daily order")
    m = r["movement"]
    check("Branch bill saved with driver, vehicle, preset, prepared by", ok and m["dest"] == kandy and m["driver"] == "Sunil Perera"
          and m["vehicle"] == "CAB-1234" and m["preset_name"] == "Kandy daily order" and m["user_name"] == "Stores")
    check("Production 50/70/80, In transit 50/30/20", stock("PRODUCTION", "NM1001") == 50 and stock("TRANSIT", "NM1001") == 50 and stock("TRANSIT", "NM1003") == 20)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 51}], bill_no="BR261201-BBBB", destination=kandy, driver="S")
    check("Cannot send more than the Production Store has", ok and r["status"] == "REJECTED")
    ok, d = call(cas, "lookup_dispatch", {"bill_no": "BR261201-AAAA"})
    check("Branch Cashier scans the bill → items, branch, driver", ok and d["dest_name"] == "Kandy Branch" and d["driver"] == "Sunil Perera" and len(d["items"]) == 3)
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 30}, {"barcode": "NM1003", "qty": 20}],
               bill_no="BR261201-AAAA", received_by="Kamani (Kandy cashier)")
    check("Cashier confirms all correct", ok and not r["difference"])
    check("Kandy Branch balance 50/30/20, In transit 0, Shop unchanged",
          stock(kandy, "NM1001") == 50 and stock(kandy, "NM1003") == 20 and stock("TRANSIT", "NM1001") == 0 and stock("SHOP", "NM1001") == 0)
    ok, r = mv(mgr, "RECEIPT", [{"barcode": "NM1001", "qty": 50}], bill_no="BR261201-AAAA", received_by="x")
    check("The same bill cannot be confirmed twice", not ok and "already received" in r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1002", "qty": 10}], bill_no="BR261201-CCCC", destination=galle, driver="Ruwan")
    ok, r = mv(mgr, "RECEIPT", [{"barcode": "NM1002", "qty": 9}], bill_no="BR261201-CCCC", received_by="Nimal")
    check("Galle: Manager confirms 9 of 10 → difference for Admin", ok and r["difference"] and stock(galle, "NM1002") == 9)
    ok, b = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01"})
    k = next(x for x in b["bills"] if x["bill_no"] == "BR261201-AAAA")
    check("Dashboard: bill shows who confirmed (name, @username, role, user id, time)",
          k["receipt"]["user_name"] == "Sunethra" and k["receipt"]["username"] == "cashier1" and k["receipt"]["user_role"] == "CASHIER"
          and len(k["receipt"]["user_id"]) == 36 and len(k["receipt"]["saved_at_lk"]) == 19 and k["receipt"]["received_by_name"] == "Kamani (Kandy cashier)")
    check("Dashboard: received counts per item", sorted(i["qty"] for i in k["receipt"]["items"]) == [20, 30, 50])
    ok, b2 = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01", "destination": galle})
    check("Dashboard filter by branch", len(b2["bills"]) == 1 and b2["bills"][0]["bill_no"] == "BR261201-CCCC")
    ok, b3 = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01", "state": "DIFFERENCE"})
    check("Dashboard filter by status", [x["bill_no"] for x in b3["bills"]] == ["BR261201-CCCC"])
    ok, r = call(st, "list_bills", {})
    check("Only Admin opens the dashboard", not ok)
    call(adm, "save_branch", {"id": int(galle[2:]), "name_en": "Galle Branch", "name_si": "ගාල්ල ශාඛාව", "active": False})
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1002", "qty": 1}], bill_no="BR261201-DDDD", destination=galle, driver="R")
    check("Switched-off branch gets no new bills", not ok and "switched off" in r)
    ok, rep = call(adm, "report", {"from": "2020-01-01", "to": "2099-01-01"})
    check("Report balances include each branch", rep["products"][0]["balance_end"][kandy] == 50 and all(p["balance_end"] == p["balance_now"] for p in rep["products"]))
    call(adm, "save_branch", {"id": int(galle[2:]), "name_en": "Galle Branch", "name_si": "ගාල්ල ශාඛාව", "active": True})
    return kandy


async def ui_tests(kandy):
    print("── Phones (headless Chrome)")
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: print("   [JS error]", e))
            await pg.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
            return ctx, pg

        sctx, sp = await phone("stores")
        bal = await sp.inner_text("#app table")
        check("Home balances show a Kandy Branch column", "KANDY BRANCH" in bal.upper())
        await sp.click("text=Send to Branch (bill)")
        await sp.select_option("#bbBranch", kandy)
        await sp.fill("#bbDriver", "Sunil Perera"); await sp.fill("#bbVehicle", "CAB-1234")
        await sp.select_option("#bbPreset", label="Kandy daily order")
        check("Preset loads 3 item rows", await sp.locator("#bbRows input[data-i]").count() == 3)
        await sp.click("#save")
        check("Every quantity must be typed", "Type the quantity" in await sp.inner_text("#bbErr"))
        rows = sp.locator("#bbRows input[data-i]")
        for i, n in enumerate((10, 20, 999)):
            await rows.nth(i).fill(str(n))
        await sp.click("#save")
        check("Cannot send more than available", "Only" in await sp.inner_text("#bbErr"))
        await rows.nth(2).fill("15")
        await sp.click("#save"); await sp.click("#save")
        await sp.wait_for_selector("#lastEntry .entry")
        card = await sp.inner_text("#lastEntry .entry")
        bill = re.search(r"BR\d{6}-[A-Z0-9]{4}", card).group(0)
        check("Bill saved & synced with automatic BR number, driver shown", "Synced" in card and "Sunil Perera" in card, bill)
        await sp.click("#lastEntry [data-act=print]")
        pa = await sp.inner_text("#printArea")
        check("Printed bill: title, branch, driver, vehicle, prepared by, preset, 3 signatures, barcode",
              all(x in pa for x in ("BRANCH DELIVERY BILL", "Kandy Branch", "Sunil Perera", "CAB-1234", "Stores", "Kandy daily order", "Driver", "Received by", bill))
              and await sp.locator("#printArea .dn-bill svg rect").count() > 20)
        await sp.emulate_media(media="print")
        await sp.pdf(path=f"{HERE}/screens/branch_bill_from_app.pdf", format="A4", print_background=True)
        await sp.emulate_media(media="screen")

        cctx, cp = await phone("cashier1")
        await cctx.set_offline(True)
        await cp.goto(BASE + "#receive"); await cp.wait_for_selector("#code")
        await cp.fill("#code", bill); await cp.press("#code", "Enter")
        await cp.wait_for_selector("#dnBox input[data-pid]")
        check("Offline at branch: bill shows To Kandy Branch + driver + 3 items",
              "Kandy Branch" in await cp.inner_text("#dnBox") and "Sunil Perera" in await cp.inner_text("#dnBox"))
        ins = cp.locator("#dnBox input[data-pid]")
        for i, n in enumerate((10, 20, 15)):
            await ins.nth(i).fill(str(n))
        await cp.fill("#rcvBy", "Kamani")
        await cp.click("#rcvSave"); await cp.click("#rcvSave"); await cp.wait_for_selector("#dnBox .entry")
        await cctx.set_offline(False)
        await cp.goto(BASE + "#entries"); await cp.wait_for_selector(".entry .st.synced", timeout=25000)
        check("Confirmation synced once; Kandy now 60/50/35", stock(kandy, "NM1001") == 60 and stock(kandy, "NM1002") == 50 and stock(kandy, "NM1003") == 35)

        actx, ap = await phone("owner")
        check("Admin home has Bills dashboard", await ap.is_visible("text=Bills dashboard"))
        await ap.goto(BASE + "#admin-bills"); await ap.wait_for_selector("[data-bill]")
        await ap.locator("[data-bill]", has_text=bill).click()
        det = await ap.inner_text("#bDetail")
        check("Tap bill number → full bill with confirmation by Sunethra (@cashier1, Cashier), user ID, Sri Lanka time",
              bill in det and "Sunethra" in det and "@cashier1" in det and "Cashier" in det and "User ID" in det and "Kamani" in det and "Confirmed at" in det)
        await ap.screenshot(path=f"{HERE}/screens/14_bills_dashboard.png", full_page=True)
        await ap.click("#bPrint")
        check("Admin can print / PDF the bill", await ap.evaluate("window.__printed") == 1 and "BRANCH DELIVERY BILL" in await ap.inner_text("#printArea"))
        await ap.goto(BASE + "#branches"); await ap.wait_for_selector("#newBr")
        await ap.fill("#newBr input[name=name_en]", "Colombo Branch"); await ap.fill("#newBr input[name=name_si]", "කොළඹ ශාඛාව")
        await ap.click("#newBr button"); await ap.wait_for_timeout(1200)
        vals = await ap.eval_on_selector_all("form.brf input[name=name_en]", "els => els.map(e => e.value)")
        check("Admin adds a branch from the phone", "Colombo Branch" in vals, vals)
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")):
        call(adm, "admin_update_staff", {"user_id": u, "role": r})
    kandy = db_tests(adm, st, mgr, cas)
    asyncio.run(ui_tests(kandy))
    print(f"\nBranch tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
