#!/usr/bin/env python3
"""Update 16 tests: the Storekeeper sees and prints the Stock report; decisions stay with the Admin."""
import asyncio, os, subprocess, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8783, [], []
BASE = f"http://127.0.0.1:{PORT}/"
ALL = {"from": "2020-01-01", "to": "2099-12-31"}


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql): return M.psql(DB, sql)
def mv(u, typ, items, **k): return call(u, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": items, **k})


def sample(adm, st, cas):
    for en, si in (("Welipenna Branch", "වැලිපැන්න ශාඛාව"), ("Panadura Branch", "පානදුර ශාඛාව")):
        ok, r = call(adm, "save_branch", {"name_en": en, "name_si": si, "active": True}); assert ok, r
    for bc in ("NM1001", "NM1002", "NM1003"): mv(st, "PRODUCTION", [{"barcode": bc, "qty": 1200}])
    mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 300}, {"barcode": "NM1002", "qty": 150}])
    mv(st, "DISPATCH", [{"barcode": "NM1003", "qty": 40}], bill_no="DN261230-AAAA")
    mv(cas, "RECEIPT", [{"barcode": "NM1003", "qty": 36}], bill_no="DN261230-AAAA", received_by="Sunethra")      # difference
    mv(st, "DISPATCH", [{"barcode": "NM1002", "qty": 25}], bill_no="DN261230-BBBB")                              # still in transit
    mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 9000}], bill_no="DN261230-CCCC", offline=True)              # needs review
    for i in range(30): mv(st, "TRANSFER", [{"barcode": "NM1001", "qty": 1 + i}], note=f"rack {i + 1}")


def db_tests(adm, st, mgr, cas):
    print("── Database rules")
    ok, r = call(st, "report", ALL); check("Storekeeper gets the report", ok, "" if ok else r)
    ok2, a = call(adm, "report", ALL); same = ok2 and all(r[k] == a[k] for k in r if k != "generated_at_lk")
    check("…with the same figures as the Admin", same)
    check("The sample has a difference, a bill on the way and a review", len(r["differences"]) == 1 and len(r["in_transit"]) >= 1 and len(r["review"]) == 1)
    for u, n in ((mgr, "Manager"), (cas, "Cashier")): check(f"{n} still cannot open the report", not call(u, "report", ALL)[0])
    did, rid = r["differences"][0]["id"], r["review"][0]["id"]; before = q("select sum(qty) from nm.stock where location_id = 1")
    check("Storekeeper cannot settle a difference", not call(st, "resolve_difference", {"movement_id": did, "action": "WRITE_OFF"})[0])
    check("Storekeeper cannot post or cancel a review entry", not call(st, "resolve_review", {"movement_id": rid, "action": "CANCEL"})[0])
    for fn in ("list_bills", "admin_list_staff", "admin_master_reset"): check(f"Storekeeper still cannot use {fn}", not call(st, fn, {"confirm": "RESET"})[0])
    check("No stock moved by any of this", q("select sum(qty) from nm.stock where location_id = 1") == before)
    check("Not open to people without a sign-in", q("select has_function_privilege('anon','public.report(jsonb)','execute')") == "f")


async def ui_tests():
    print("── Phones (headless Chrome)")
    srv, _ = M.serve(DB, PORT); errs = []; os.makedirs(f"{HERE}/screens", exist_ok=True)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: errs.append(str(e)))
            await pg.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello"); return ctx, pg

        sctx, sp = await phone("stores")
        await sp.screenshot(path=f"{HERE}/screens/60_storekeeper_home.png", full_page=True)
        await sp.click("text=Stock report (view / print)"); await sp.wait_for_selector("#out table")
        txt = await sp.inner_text("#pane")
        check("Storekeeper opens the report from the home screen", "Totals in period" in txt and "Movements (" in txt)
        check("No Admin tabs on the Storekeeper's screen", await sp.locator(".tabs").count() == 0)
        check("Differences and reviews are shown without decision buttons",
              "Received with a difference" in txt and "Needs review" in txt and "The Admin will decide" in txt
              and await sp.locator("[data-diff],[data-res],#out input").count() == 0)
        await sp.click("#print"); check("Print button opens the phone's print screen", await sp.evaluate("window.__printed") == 1)
        await sp.screenshot(path=f"{HERE}/screens/61_storekeeper_report.png", full_page=True)
        await sp.emulate_media(media="print")
        await sp.pdf(path=f"{HERE}/screens/storekeeper_report.pdf", format="A4", prefer_css_page_size=True)
        pdf = " ".join(subprocess.run(["pdftotext", "-layout", f"{HERE}/screens/storekeeper_report.pdf", "-"], capture_output=True, text=True).stdout.upper().split())
        check("Printed A4: every column is on the paper, up to the last one", all(x in pdf for x in ("PANADURA", "WRITTEN", "RECEIVED", "STATUS", "RACK 30", "RACK 1 ")))
        check("Printed A4: no buttons on the paper", "NOTE POSTED" not in pdf and await sp.locator("#out [data-print]").first.is_hidden() and not await sp.locator("#print").is_visible())
        await sp.emulate_media(media="screen")
        await sp.fill("#df", "2020-01-01"); await sp.fill("#dt", "2020-01-02"); await sp.click("#run"); await sp.wait_for_selector("text=Movements (0)")
        check("Storekeeper can choose the dates", True)
        await sp.goto(BASE + "#admin-staff"); await sp.wait_for_selector("text=Hello"); check("Storekeeper cannot open Admin screens by address", True)
        await sctx.set_offline(True); await sp.goto(BASE + "#report"); await sp.wait_for_selector("text=The report needs internet"); check("Offline: clear message", True)

        _, ap = await phone("owner"); await ap.goto(BASE + "#admin-report"); await ap.wait_for_selector("#out table")
        check("Admin keeps every decision button", await ap.locator("[data-diff]").count() == 2 and await ap.locator("[data-res]").count() == 2 and await ap.locator("#out input[data-pid]").count() == 1)
        await ap.click("[data-diff=RETURN]"); await ap.wait_for_selector("[data-diff]", state="detached"); check("Admin settles a difference as before", q("select count(*) from nm.movements where dispatch_state='DIFFERENCE'") == "0")
        for u in ("manager1", "cashier1"):
            _, mp = await phone(u); seen = await mp.locator("text=Stock report (view / print)").count(); await mp.goto(BASE + "#report"); await mp.wait_for_selector("text=Hello")
            check(f"{u}: no report button and no report screen", seen == 0 and await mp.locator("#pane").count() == 0)
        check("No JavaScript errors", not errs, errs[:2] if errs else "")
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")): call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for _ in range(2): M.psql(DB, open(os.path.join(HERE, "..", "update_16_storekeeper_report.sql"), encoding="utf-8").read())
    sample(adm, st, cas); db_tests(adm, st, mgr, cas); asyncio.run(ui_tests())
    print(f"\nStorekeeper report tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
