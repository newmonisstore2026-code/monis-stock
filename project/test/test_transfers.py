#!/usr/bin/env python3
"""Update 9 tests: staff linked to a place, branch -> branch transfers (TR), branch -> Main Shop returns (RT)
   with reasons, Returns write-off, expiry warning."""
import asyncio, os, re, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8778, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def stock(code, bc):
    return int(M.psql(DB, f"select coalesce((select qty from nm.stock s join nm.products p on p.id=s.product_id join nm.locations l on l.id=s.location_id where l.code='{code}' and p.barcode='{bc}'),0);"))


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": items, **kw})


def db_tests(adm, st, wmgr, pmgr, smgr, wcas):
    print("── Database rules")
    _, r = call(adm, "save_branch", {"name_en": "Welipenna", "name_si": "වැලිපැන්න"}); wel = next(b for b in r["branches"] if b["name_en"] == "Welipenna")["code"]
    _, r = call(adm, "save_branch", {"name_en": "Panadura", "name_si": "පානදුර"}); pan = next(b for b in r["branches"] if b["name_en"] == "Panadura")["code"]
    ok, r = call(adm, "admin_update_staff", {"user_id": wmgr, "location": wel})
    check("Admin links a Manager to Welipenna", ok and next(x for x in r if x["user_id"] == wmgr)["location"] == wel)
    call(adm, "admin_update_staff", {"user_id": pmgr, "location": pan}); call(adm, "admin_update_staff", {"user_id": wcas, "location": wel})
    ok, r = call(adm, "admin_update_staff", {"user_id": smgr, "location": "NOWHERE"})
    check("Unknown place refused", not ok, r)
    me = call(wmgr, "app_bootstrap")[1]["me"]
    check("Manager's sign-in knows their place", me["location"] == wel, me)
    # stock to Welipenna
    mv(st, "PRODUCTION", [{"barcode": "NM1001", "qty": 100}, {"barcode": "NM1002", "qty": 100}, {"barcode": "NM1003", "qty": 100}])
    mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 40}, {"barcode": "NM1002", "qty": 30}, {"barcode": "NM1003", "qty": 20}],
       destination=wel, driver="S", bill_no="BR261212-W001")
    ok, r = mv(wcas, "RECEIPT", [{"barcode": "NM1001", "qty": 40}, {"barcode": "NM1002", "qty": 30}, {"barcode": "NM1003", "qty": 20}], bill_no="BR261212-W001", received_by="K")
    check("Welipenna cashier receives a Welipenna bill", ok and stock(wel, "NM1001") == 40, r if not ok else "")
    # transfer Welipenna -> Panadura
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 10}], source=wel, destination=pan, driver="Kasun", bill_no="TR261212-AAAA")
    check("Welipenna Manager: transfer bill Welipenna → Panadura (TR…)", ok and r["status"] == "POSTED" and stock(wel, "NM1001") == 30 and r["movement"]["kind"] == "TR", r if not ok else "")
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source=pan, destination=wel, driver="K", bill_no="TR261212-BBBB")
    check("Welipenna Manager cannot send from Panadura", not ok and "only send from Welipenna" in r, r)
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source="SHOP", destination=pan, driver="K", bill_no="BR261212-CCCC")
    check("Welipenna Manager cannot send from the Main Shop", not ok, r)
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source=wel, destination=wel, driver="K", bill_no="TR261212-DDDD")
    check("Cannot transfer a branch to itself", not ok, r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 1}], source=wel, destination=pan, driver="K", bill_no="TR261212-EEEE")
    check("Storekeeper cannot make branch bills", not ok, r)
    ok, r = mv(wcas, "RECEIPT", [{"barcode": "NM1001", "qty": 10}], bill_no="TR261212-AAAA", received_by="K")
    check("Welipenna staff cannot receive Panadura's bill", not ok and "This bill is for Panadura" in r, r)
    ok, r = mv(pmgr, "RECEIPT", [{"barcode": "NM1001", "qty": 10}], bill_no="TR261212-AAAA", received_by="Nadee")
    check("Panadura Manager receives the transfer", ok and stock(pan, "NM1001") == 10, r if not ok else "")
    # return Welipenna -> Main Shop with reasons
    pid = {p["barcode"]: p["id"] for p in call(adm, "app_bootstrap")[1]["products"]}
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 5}], source=wel, destination="SHOP", driver="K", bill_no="RT261212-FFFF")
    check("Return needs a reason for every item", not ok and "reason" in r.lower(), r)
    rs = [{"product_id": pid["NM1001"], "reason": "UNSOLD"}, {"product_id": pid["NM1002"], "reason": "EXPIRED"}, {"product_id": pid["NM1003"], "reason": "DAMAGED"}]
    ok, r = mv(wmgr, "DISPATCH", [{"barcode": "NM1001", "qty": 5}, {"barcode": "NM1002", "qty": 4}, {"barcode": "NM1003", "qty": 3}],
               source=wel, destination="SHOP", driver="K", bill_no="RT261212-GGGG", reasons=rs)
    it = {i["barcode"]: i for i in r["movement"]["items"]} if ok else {}
    check("Welipenna Manager: return bill to Main Shop (RT…) with reasons", ok and it["NM1002"]["reason"] == "EXPIRED" and r["movement"]["kind"] == "RT", r if not ok else it)
    ok, r = mv(smgr, "RECEIPT", [{"barcode": "NM1001", "qty": 5}, {"barcode": "NM1002", "qty": 4}, {"barcode": "NM1003", "qty": 3}], bill_no="RT261212-GGGG", received_by="Ranga")
    check("Main Shop receives: Unsold into Main Shop stock, Expired/Damaged into Returns",
          ok and stock("SHOP", "NM1001") == 5 and stock("RETURNS", "NM1002") == 4 and stock("RETURNS", "NM1003") == 3 and stock("SHOP", "NM1002") == 0, r if not ok else "")
    ok, r = call(wmgr, "write_off_returns", {"items": [{"product_id": pid["NM1002"], "qty": 4}]})
    check("Only the Admin can write off returns", not ok, r)
    ok, r = call(adm, "write_off_returns", {"items": [{"product_id": pid["NM1002"], "qty": 4}, {"product_id": pid["NM1003"], "qty": 3}], "note": "old stock"})
    check("Admin writes off Returns → loss", ok and stock("RETURNS", "NM1002") == 0 and stock("LOSS", "NM1002") == 4)
    tot = M.psql(DB, "select sum(qty) from nm.stock")
    check("No pieces lost or made up (300 in total incl. written off)", int(tot) == 300, tot)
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

        wctx, wp = await phone("wmanager")
        check("Welipenna Manager home: 'Send / return from Welipenna (bill)'", await wp.is_visible("text=Send / return from Welipenna"))
        await wp.click("text=Send / return from Welipenna")
        await wp.wait_for_selector("#bbBranch")
        opts = await wp.eval_on_selector_all("#bbBranch option", "els => els.map(e => e.textContent)")
        check("Send to: Main Shop (return) or Panadura – not Welipenna itself",
              any("Main Shop (return)" in o for o in opts) and any("Panadura" in o for o in opts) and not any(o.startswith("Welipenna") for o in opts), opts)
        await wp.select_option("#bbBranch", "SHOP"); await wp.fill("#bbDriver", "Kasun")
        await wp.select_option("#pick", "NM1001"); await wp.fill("#bbRows input[data-i='0']", "6")
        await wp.select_option("#pick", "NM1003"); await wp.fill("#bbRows input[data-i='1']", "2")
        check("Return shows a reason list for each item", await wp.locator("#bbRows select[data-r]").count() == 2)
        await wp.select_option("#bbRows select[data-r='1']", "DAMAGED")
        await wp.click("#save")
        check("Confirm box shows the reasons", "Damaged" in await wp.inner_text("#confirm") and "Unsold" in await wp.inner_text("#confirm"))
        await wp.click("#save"); await wp.wait_for_selector("#lastEntry .entry")
        card = await wp.inner_text("#lastEntry .entry")
        rt = re.search(r"RT\d{6}-[A-Z0-9]{4}", card)
        check("Return bill RT… saved & synced", bool(rt) and "Synced" in card, card[:120])
        await wp.click("#lastEntry [data-act=print]")
        pa = await wp.inner_text("#printArea")
        check("Printed RETURN BILL: Welipenna → Main Shop with reasons", "RETURN BILL" in pa and "Welipenna → Main Shop" in pa and "Damaged" in pa, pa[:160])
        await wp.emulate_media(media="print"); await wp.pdf(path=f"{HERE}/screens/Sample-Return-bill.pdf", format="A4", print_background=True); await wp.emulate_media(media="screen")
        # transfer to Panadura
        await wp.goto(BASE + "#home"); await wp.goto(BASE + "#branchbill"); await wp.wait_for_selector("#bbBranch"); await wp.wait_for_timeout(300)
        await wp.select_option("#bbBranch", pan); await wp.fill("#bbDriver", "Kasun")
        await wp.select_option("#pick", "NM1001"); await wp.fill("#bbRows input[data-i='0']", "4")
        check("No reason list on a branch-to-branch transfer", await wp.locator("#bbRows select[data-r]").count() == 0)
        await wp.click("#save"); await wp.click("#save"); await wp.wait_for_selector("#lastEntry .entry")
        tr = re.search(r"TR\d{6}-[A-Z0-9]{4}", await wp.inner_text("#lastEntry .entry")).group(0)
        await wp.click("#lastEntry [data-act=print]")
        check("Printed BRANCH TRANSFER BILL Welipenna → Panadura", "BRANCH TRANSFER BILL" in await wp.inner_text("#printArea") and "Welipenna → Panadura" in await wp.inner_text("#printArea"))
        # Main Shop manager receives the return
        sctx, sp = await phone("shopmgr")
        await sp.goto(BASE + "#receive"); await sp.wait_for_selector("#code")
        await sp.fill("#code", rt.group(0)); await sp.press("#code", "Enter"); await sp.wait_for_selector("#dnBox input[data-pid]")
        check("Receiving screen shows the reason", "Damaged" in await sp.inner_text("#dnBox"))
        ins = sp.locator("#dnBox input[data-pid]")
        await ins.nth(0).fill("6"); await ins.nth(1).fill("2"); await sp.fill("#rcvBy", "Ranga")
        await sp.click("#rcvSave"); await sp.click("#rcvSave"); await sp.wait_for_selector("#dnBox .entry")
        check("Main Shop: 6 unsold added, 2 damaged to Returns", stock("SHOP", "NM1001") == 11 and stock("RETURNS", "NM1003") == 2)
        pctx, pp = await phone("pmanager")
        await pp.goto(BASE + "#receive"); await pp.wait_for_selector("#code")
        await pp.fill("#code", tr); await pp.press("#code", "Enter"); await pp.wait_for_selector("#dnBox input[data-pid]")
        await pp.fill("#dnBox input[data-pid]", "4"); await pp.fill("#rcvBy", "Nadee")
        await pp.click("#rcvSave"); await pp.click("#rcvSave"); await pp.wait_for_selector("#dnBox .entry")
        check("Panadura receives the transfer", stock(pan, "NM1001") == 14)
        # Admin: staff place, write-off, dashboard, expiry warning
        actx, ap = await phone("owner")
        await ap.goto(BASE + "#admin-staff"); await ap.wait_for_selector("[data-f=loc]")
        check("Staff screen shows each person's place", await ap.locator("[data-f=loc]").count() >= 5 and await ap.locator("#ns select[name=l]").count() == 1)
        await ap.goto(BASE + "#admin-bills"); await ap.wait_for_selector("#woBtn")
        check("Bills dashboard shows returned damaged items to write off", "Returned expired / damaged" in await ap.inner_text("#bReturns"))
        await ap.click("#woBtn"); await ap.click("#woBtn"); await ap.wait_for_timeout(1200)
        check("Admin writes off from the phone", stock("RETURNS", "NM1003") == 0 and stock("LOSS", "NM1003") == 5)
        lst = await ap.inner_text("#bList")
        check("Dashboard lists the return and transfer bills", rt.group(0) in lst and tr in lst and "Welipenna → Main Shop" in lst)
        M.psql(DB, """insert into nm.movement_batches (movement_id, product_id, batch_no, mfd, exp)
                      select m.id, 1, 'OLD-1', current_date - 5, current_date + 1 from nm.movements m where m.type='PRODUCTION' limit 1;""")
        await ap.goto(BASE + "#home"); await ap.click("#refresh"); await ap.wait_for_timeout(1200)
        check("Home warns about batches expiring soon", "expiring soon" in (await ap.inner_text("#app")).lower() and "OLD-1" in await ap.inner_text("#app"))
        await ap.screenshot(path=f"{HERE}/screens/30_admin_home_expiring.png", full_page=True)
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores")
    wmgr = signup("wmanager", "Welipenna Mgr"); pmgr = signup("pmanager", "Panadura Mgr"); smgr = signup("shopmgr", "Ranga"); wcas = signup("wcashier", "W Cashier")
    for u, r in ((st, "STOREKEEPER"), (wmgr, "MANAGER"), (pmgr, "MANAGER"), (smgr, "MANAGER"), (wcas, "CASHIER")):
        call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for _ in range(2):
        M.psql(DB, open(os.path.join(HERE, "..", "update_9_transfers_returns.sql")).read())
    wel, pan = db_tests(adm, st, wmgr, pmgr, smgr, wcas)
    asyncio.run(ui_tests(wel, pan))
    print(f"\nTransfer tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
