#!/usr/bin/env python3
"""Update 6 tests: a bill with a barcode for every send.
   Production Store -> Mini Store (MS bill), Mini Store -> Branch (Storekeeper), Shop -> Branch (Manager)."""
import asyncio, os, re, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8776, [], []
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
    ok, r = call(adm, "save_branch", {"name_en": "Welipenna", "name_si": "වැලිපැන්න"}); wel = next(b for b in r["branches"] if b["name_en"] == "Welipenna")["code"]
    ok, r = call(adm, "save_branch", {"name_en": "Panadura", "name_si": "පානදුර"}); pan = next(b for b in r["branches"] if b["name_en"] == "Panadura")["code"]
    for bc in ("NM1001", "NM1002", "NM1003"):
        mv(st, "PRODUCTION", [{"barcode": bc, "qty": 200}])

    pid = {p["barcode"]: p["id"] for p in call(st, "app_bootstrap")[1]["products"]}
    bt = [{"product_id": pid["NM1001"], "batch_no": "fb-1212", "mfd": "2026-12-12", "exp": "2026-12-15", "rack_size": 50},
          {"product_id": pid["NM1002"], "batch_no": "SB-1212", "mfd": "2026-12-12", "exp": "2026-12-14", "rack_size": 25}]
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 40}], bill_no="MS261212-ZZZZ", batches=bt[:1])
    check("Mini Store bill refused when an item has no batch details", not ok and "every item" in r, r)
    bad = [dict(bt[0], exp="2026-12-01"), bt[1]]
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 40}], bill_no="MS261212-ZZZZ", batches=bad)
    check("Expiry before manufacture date refused", not ok and "before the manufacture" in r, r)
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 40}], bill_no="MS261212-AAAA", batches=bt)
    check("Production → Mini Store saves bill MS… and moves stock at once",
          ok and r["status"] == "POSTED" and r["movement"]["bill_no"] == "MS261212-AAAA" and r["movement"]["dest"] == "MINI"
          and stock("MINI", "NM1001") == 50 and stock("PRODUCTION", "NM1001") == 150, r if not ok else "")
    it = {i["barcode"]: i for i in r["movement"]["items"]} if ok else {}
    check("Bill keeps batch no, MFD, EXP and rack size for each item",
          ok and it["NM1001"]["batch_no"] == "FB-1212" and it["NM1001"]["exp"] == "2026-12-15" and it["NM1002"]["rack_size"] == 25, it)
    rs = {p["barcode"]: p["rack_size"] for p in call(st, "app_bootstrap")[1]["products"]}
    check("App remembers rack size per item (50 / 25)", rs["NM1001"] == 50 and rs["NM1002"] == 25, rs)
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 1}], bill_no="MS261212-AAAA", batches=bt[:1])
    check("Same Mini Store bill number cannot be used twice", not ok and "already used" in r, r)
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 1}], bill_no="XX1", batches=bt[:1])
    check("Bad bill number refused", not ok, r)
    ok, r = mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 1}])
    check("Old phones without a bill number still work", ok and r["status"] == "POSTED" and r["movement"]["bill_no"] is None)

    rid = str(uuid.uuid4())
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 20}, {"barcode": "NM1002", "qty": 10}], rid=rid, source="MINI",
               destination=wel, driver="Sunil", bill_no="BR261212-MINI")
    check("Storekeeper: Mini Store → Welipenna bill, stock leaves the Mini Store",
          ok and r["status"] == "POSTED" and r["movement"]["from"] == "MINI" and r["movement"]["dest"] == wel
          and stock("MINI", "NM1001") == 31 and stock("TRANSIT", "NM1001") == 20, r if not ok else "")
    ok, r2 = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 20}, {"barcode": "NM1002", "qty": 10}], rid=rid, source="MINI",
                destination=wel, driver="Sunil", bill_no="BR261212-MINI")
    check("Same save sent twice is counted once", ok and r2["duplicate"] and stock("MINI", "NM1001") == 31)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1003", "qty": 5}], source="MINI", destination=wel, driver="S", bill_no="BR261212-NONE")
    check("Cannot send from the Mini Store what it does not have", ok and r["status"] == "REJECTED", r)
    ok, r = mv(mgr, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source="MINI", destination=wel, driver="S", bill_no="BR261212-MGR1")
    check("Manager cannot send from the Mini Store", not ok and "FORBIDDEN" in r, r)

    # Shop -> branch (Manager)
    mv(mgr, "COLLECTION", [{"barcode": "NM1001", "qty": 30}], note="for shop")
    ok, r = mv(mgr, "DISPATCH", [{"barcode": "NM1001", "qty": 12}], source="SHOP", destination=pan, driver="Kasun", bill_no="BR261212-SHOP")
    check("Manager: Shop → Panadura bill, stock leaves the Shop",
          ok and r["status"] == "POSTED" and r["movement"]["from"] == "SHOP" and stock("SHOP", "NM1001") == 18, r if not ok else "")
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source="SHOP", destination=pan, driver="K", bill_no="BR261212-STK1")
    check("Storekeeper cannot send from the Shop", not ok, r)
    ok, r = mv(mgr, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source="SHOP", destination="SHOP", bill_no="DN261212-SS11")
    check("Shop cannot send a delivery note to itself", not ok, r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source="MOON", destination=wel, driver="K", bill_no="BR261212-MOON")
    check("Unknown 'send from' place refused", not ok, r)

    # old way still works: Production -> branch with no source given
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1003", "qty": 7}], destination=pan, driver="Ravi", bill_no="BR261212-PROD")
    check("Production Store → branch (as before) still works", ok and r["movement"]["from"] == "PRODUCTION" and stock("PRODUCTION", "NM1003") == 193)

    # branch receives Mini Store bill short -> Admin returns missing to the Mini Store
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 20}, {"barcode": "NM1002", "qty": 8}], bill_no="BR261212-MINI", received_by="Kamani")
    check("Welipenna scans and confirms Mini Store bill (2 short)", ok and r["difference"] and stock(wel, "NM1002") == 8, r if not ok else "")
    d = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01", "state": "DIFFERENCE"})[1]["bills"][0]
    ok, r = call(adm, "resolve_difference", {"movement_id": d["id"], "action": "RETURN"})
    check("Admin 'return missing' puts the 2 back in the Mini Store (where it came from)",
          ok and stock("MINI", "NM1002") == 32 and stock("TRANSIT", "NM1002") == 0 and stock("PRODUCTION", "NM1002") == 160)
    ok, r = mv(cas, "RECEIPT", [{"barcode": "NM1001", "qty": 12}], bill_no="BR261212-SHOP", received_by="Nadee")
    check("Panadura confirms the Shop bill", ok and not r["difference"] and stock(pan, "NM1001") == 12)

    ok, r = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01"})
    nos = [b["bill_no"] for b in r["bills"]]
    check("Bills dashboard lists every bill incl. Mini Store bill", all(x in nos for x in ("MS261212-AAAA", "BR261212-MINI", "BR261212-SHOP", "BR261212-PROD")), nos)
    ok, r = call(adm, "list_bills", {"from": "2020-01-01", "to": "2099-01-01", "destination": "MINI"})
    check("Dashboard filter 'Mini Store' shows only Mini Store bills", [b["bill_no"] for b in r["bills"]] == ["MS261212-AAAA"])
    tot = M.psql(DB, "select sum(qty) from nm.stock where location_id <> 5")
    check("No pieces lost or made up (total = 600)", int(tot) == 600, tot)
    return wel, pan


async def ui_tests(wel, pan):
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

        async def pdf(pg, name):
            await pg.emulate_media(media="print")
            await pg.pdf(path=f"{HERE}/screens/{name}", format="A4", print_background=True)
            await pg.emulate_media(media="screen")

        sctx, sp = await phone("stores")
        # 1) Production -> Mini Store with a bill
        check("Home shows the app version", "App version 2." in await sp.inner_text("#app"))
        await sp.click("text=Send to Mini Store")
        await sp.fill("#code", "NM1003"); await sp.press("#code", "Enter")
        await sp.fill("#qty", "25"); await sp.click("#add")
        check("Batch number is required", "batch number" in await sp.inner_text("#qerr"))
        await sp.fill("#bBatch", "lt-1212"); await sp.fill("#bExp", "2026-12-19"); await sp.fill("#bRack", "10"); await sp.click("#add")
        await sp.fill("#code", "NM1001"); await sp.press("#code", "Enter")
        check("Rack size already filled in from last time (50)", await sp.input_value("#bRack") == "50")
        await sp.fill("#bBatch", "FB-1212B"); await sp.fill("#bExp", "2026-12-11"); await sp.fill("#qty", "120"); await sp.click("#add")
        check("Expiry before MFD refused on the phone", "before" in await sp.inner_text("#qerr"))
        await sp.fill("#bExp", "2026-12-15"); await sp.click("#add")
        ln = await sp.inner_text("#lines")
        check("Line shows racks: 120 at 50 = 50 + 50 + 20", "50 + 50 + 20" in ln and "10 + 10 + 5" in ln, ln)
        await sp.click("#save"); await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry")
        card = await sp.inner_text("#lastEntry .entry")
        m = re.search(r"MS\d{6}-[A-Z0-9]{4}", card)
        check("Mini Store send: bill MS… made and synced", bool(m) and "Synced" in card, card[:120])
        await sp.click("#lastEntry [data-act=print]")
        pa = await sp.inner_text("#printArea")
        check("Mini Store bill prints with title, barcode, batch, dates, signatures",
              m and m.group(0) in pa and "MINI STORE TRANSFER BILL" in pa and "Sent by" in pa and "LT-1212" in pa and "2026-12-19" in pa
              and await sp.locator("#printArea .dn-bill svg rect").count() > 20)
        toks = await sp.locator("#printArea .tk").all_inner_texts()
        check("6 rack tokens printed (3 + 3) and quantities add up to the bill",
              len(toks) == 6 and sum(int(re.search(r"(\d+) pcs", t).group(1)) for t in toks) == 145 and sum("3 of 3" in t for t in toks) == 2, [t.replace("\n", " | ")[:90] for t in toks[:2]])
        await sp.emulate_media(media="print")
        box = await sp.evaluate("""() => { document.body.classList.add('print-note'); const t = document.querySelector('#printArea .tk');
            const r = t.getBoundingClientRect(); const ts = [...document.querySelectorAll('#printArea .tk')].map(x => x.getBoundingClientRect());
            return {w: r.width, h: r.height, gap: ts[1].left - ts[0].right, cols: new Set(ts.map(x => Math.round(x.left))).size}; }""")
        check("Tokens are 2 × 2 inches, 1 cm apart, 3 columns", abs(box["w"] - 192) < 2 and abs(box["h"] - 192) < 2 and abs(box["gap"] - 37.8) < 2 and box["cols"] == 3, box)
        await sp.emulate_media(media="screen")
        await sp.screenshot(path=f"{HERE}/screens/20_mini_store_bill_saved.png", full_page=True)
        await pdf(sp, "Sample-Mini-Store-bill.pdf")
        check("Mini Store now has 25 of item 3", stock("MINI", "NM1003") == 25)

        # 2) Storekeeper: Mini Store -> Welipenna, offline first
        await sp.goto(BASE + "#branchbill"); await sp.wait_for_selector("#bbSrc")
        check("Branch bill screen asks 'Send from' (Production Store / Mini Store)", "Mini Store" in await sp.inner_text("#bbSrc"))
        await sp.click("#bbSrc [data-src=MINI]")
        await sctx.set_offline(True)
        await sp.select_option("#bbBranch", wel); await sp.fill("#bbDriver", "Sunil Perera"); await sp.fill("#bbVehicle", "CAB-1234")
        await sp.fill("#code", "NM1003"); await sp.press("#code", "Enter")
        await sp.fill("#bbRows input[data-i='0']", "30")
        await sp.click("#save")
        check("Cannot put more than the Mini Store has", "Only 25" in await sp.inner_text("#bbErr") and "Mini Store" in await sp.inner_text("#bbErr"))
        await sp.fill("#bbRows input[data-i='0']", "20")
        await sp.click("#save")
        check("Confirm box shows From Mini Store → Welipenna", "From Mini Store" in await sp.inner_text("#confirm") and "Welipenna" in await sp.inner_text("#confirm"))
        await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry")
        card = await sp.inner_text("#lastEntry .entry")
        bill = re.search(r"BR\d{6}-[A-Z0-9]{4}", card).group(0)
        check("Saved offline on the phone first", "Pending" in card or "pending" in card.lower(), card[:80])
        await sp.click("#lastEntry [data-act=print]")
        pa = await sp.inner_text("#printArea")
        check("Branch bill printed offline shows Mini Store → Welipenna", "Mini Store → Welipenna" in pa and bill in pa and "Sunil Perera" in pa, pa[:200])
        await pdf(sp, "Sample-Mini-Store-to-Branch-bill.pdf")
        await sctx.set_offline(False)
        await sp.goto(BASE + "#entries"); await sp.wait_for_function("document.querySelectorAll('.entry .st.pending').length === 0", timeout=25000)
        check("Synced when back online; Mini Store 5 left, 20 on the way", stock("MINI", "NM1003") == 5 and stock("TRANSIT", "NM1003") == 27)  # 7 still on the way from the earlier Production bill

        # 3) Manager: Shop -> Panadura
        mctx, mp = await phone("manager1")
        check("Manager home has 'Send from Main Shop to Branch (bill)'", await mp.is_visible("text=Send from Main Shop to Branch"))
        await mp.click("text=Send from Main Shop to Branch")
        await mp.wait_for_selector("#bbBranch")
        check("Manager sends only from the Shop", "Shop" in await mp.inner_text("#app .card") and await mp.locator("#bbSrc").count() == 0)
        await mp.select_option("#bbBranch", pan); await mp.fill("#bbDriver", "Kasun")
        await mp.fill("#code", "NM1001"); await mp.press("#code", "Enter")
        await mp.fill("#bbRows input[data-i='0']", "5")
        await mp.click("#save"); await mp.click("#save"); await mp.wait_for_selector("#lastEntry .entry")
        card = await mp.inner_text("#lastEntry .entry")
        sbill = re.search(r"BR\d{6}-[A-Z0-9]{4}", card).group(0)
        check("Shop → Panadura bill saved & synced", "Synced" in card and stock("SHOP", "NM1001") == 13)
        await mp.click("#lastEntry [data-act=print]")
        check("Shop bill prints Shop → Panadura", "Shop → Panadura" in await mp.inner_text("#printArea"))
        await pdf(mp, "Sample-Shop-to-Branch-bill.pdf")

        # 4) Branch cashier scans both
        cctx, cp = await phone("cashier1")
        for bno, n, place in ((bill, 20, wel), (sbill, 5, pan)):
            await cp.goto(BASE + "#receive"); await cp.wait_for_selector("#code")
            await cp.fill("#code", bno); await cp.press("#code", "Enter")
            await cp.wait_for_selector("#dnBox input[data-pid]")
            await cp.fill("#dnBox input[data-pid]", str(n)); await cp.fill("#rcvBy", "Kamani")
            await cp.click("#rcvSave"); await cp.click("#rcvSave"); await cp.wait_for_selector("#dnBox .entry")
        check("Branches confirm by scanning: Welipenna +20, Panadura +5",
              stock(wel, "NM1003") == 20 and stock(pan, "NM1001") == 17)

        # 5) Admin dashboard
        actx, ap = await phone("owner")
        await ap.goto(BASE + "#admin-bills"); await ap.wait_for_selector("[data-bill]")
        lst = await ap.inner_text("#bList")
        check("Dashboard shows From → To for each bill", "Mini Store → Welipenna" in lst and "Shop → Panadura" in lst and "Production Store (Main Store) → Mini Store" in lst)
        await ap.screenshot(path=f"{HERE}/screens/21_bills_dashboard_all.png", full_page=True)
        mbill = re.search(r"MS\d{6}-[A-Z0-9]{4}", lst).group(0)
        await ap.locator("[data-bill]", has_text=mbill).click()
        await ap.click("#bPrint")
        check("Admin reprints a Mini Store bill", "MINI STORE TRANSFER BILL" in await ap.inner_text("#printArea"))
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")):
        call(adm, "admin_update_staff", {"user_id": u, "role": r})
    # prove the update script also runs on an existing database, twice
    for _ in range(2):
        M.psql(DB, open(os.path.join(HERE, "..", "update_6_all_bills.sql")).read())
    wel, pan = db_tests(adm, st, mgr, cas)
    asyncio.run(ui_tests(wel, pan))
    print(f"\nAll-bills tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
