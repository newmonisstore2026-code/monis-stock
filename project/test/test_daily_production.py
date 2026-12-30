#!/usr/bin/env python3
"""Update 17 tests: packets + produced by on Production intake, and the daily production sheet for the file."""
import asyncio, datetime, os, subprocess, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8784, [], []
BASE = f"http://127.0.0.1:{PORT}/"
LK = datetime.timezone(datetime.timedelta(hours=5, minutes=30))
NOW = datetime.datetime.now(LK); TODAY = NOW.date().isoformat(); YDAY = (NOW.date() - datetime.timedelta(days=1)).isoformat()


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql): return M.psql(DB, sql)
def bt(pid, no, **k): return {"product_id": pid, "batch_no": no, "mfd": TODAY, "exp": "2099-01-10", **k}
def prod(u, rows, **k):
    return call(u, "post_movement", {"request_id": k.pop("rid", None) or str(uuid.uuid4()), "type": "PRODUCTION",
                                     "items": [{"product_id": r["product_id"], "qty": r.pop("qty")} for r in rows], "batches": rows, **k})
def day(u, d=""): return call(u, "daily_production", {"date": d})


def db_tests(adm, st, mgr, cas):
    print("── Database rules")
    ok, r = day(st); check("Empty day gives an empty report", ok and r["entries"] == [] and r["date"] == TODAY, r if not ok else "")
    rid = str(uuid.uuid4()); rows = lambda: [bt(1, "rb-1", qty=1200, packets=120, produced_by=" Kamal Perera "), bt(2, "RK-1", qty=500, packets="50", produced_by="Nimal")]
    ok, r = prod(st, rows(), rid=rid); check("Production saved with packets and produced by", ok, r if not ok else "")
    it = {i["product_id"]: i for i in r["movement"]["items"]}
    check("The saved entry shows them", it[1]["packets"] == 120 and it[1]["produced_by"] == "Kamal Perera" and it[2]["packets"] == 50)
    ok, r = prod(st, rows(), rid=rid); check("Same save twice is counted once", ok and r["duplicate"] and len(day(st)[1]["entries"]) == 2)
    for bad in ("-1", "1.5", "abc"): check(f"Refuses packets '{bad}'", not prod(st, [bt(1, "X", qty=5, packets=bad)])[0])
    ok, r = prod(st, [bt(3, "OLD-APP", qty=40)]); check("Older app version without the new fields still saves", ok, r if not ok else "")
    ok, r = call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "PRODUCTION", "items": [{"product_id": 3, "qty": 5}]}); check("…and entries without a batch too", ok)
    y = datetime.datetime.now(LK) - datetime.timedelta(days=1)
    ok, r = prod(st, [bt(1, "YDAY", qty=700, packets=70, produced_by="Sunil")], saved_at=y.isoformat(), offline=True); check("An offline entry from yesterday is accepted", ok and r["status"] == "POSTED", r if not ok else "")
    call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "TRANSFER", "items": [{"product_id": 1, "qty": 300}], "bill_no": "MS261230-AAAA",
                               "batches": [bt(1, "RB-1", rack_size=50)]})
    ok, r = day(adm); e = r["entries"]
    check("Admin sees today's 4 lines only", ok and [x["batch_no"] for x in e] == ["RB-1", "RK-1", "OLD-APP", None], [x["batch_no"] for x in e])
    check("Line has item, batch, quantity, packets, produced by, entered by and time", e[0]["name_en"] == "Boruwa" and e[0]["qty"] == 1200 and e[0]["packets"] == 120 and e[0]["produced_by"] == "Kamal Perera" and e[0]["entered_by"] == "Stores" and e[0]["saved_at_lk"].startswith(TODAY))
    b = {p["id"]: p["balance"] for p in r["products"]}
    check("Stock on the sheet = live balances", all(b[int(k)][c] == v[c] for k, v in call(adm, "app_bootstrap")[1]["balances"].items() for c in ("PRODUCTION", "MINI", "SHOP")) and b[1]["PRODUCTION"] == 1600 and b[1]["MINI"] == 300, b[1])
    ok, r = day(st, YDAY); check("Yesterday: its own entry and its own closing stock", ok and [x["batch_no"] for x in r["entries"]] == ["YDAY"] and r["products"][0]["balance"]["PRODUCTION"] == 700, r["products"][0]["balance"])
    for u, n in ((mgr, "Manager"), (cas, "Cashier")): check(f"{n} cannot open it", not day(u)[0])
    check("Not open to people without a sign-in; tables closed", q("select has_function_privilege('anon','public.daily_production(jsonb)','execute') or has_function_privilege('anon','public.post_movement(jsonb)','execute') or has_function_privilege('authenticated','nm.movement_json(bigint)','execute') or has_table_privilege('authenticated','nm.movement_batches','select')") == "f")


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
        await sp.screenshot(path=f"{HERE}/screens/70_home.png")
        await sp.goto(BASE + "#move-PRODUCTION"); await sp.wait_for_selector("#pick"); await sp.select_option("#pick", "NM1002")
        await sp.fill("#bBatch", "rk-2"); await sp.fill("#bExp", "2099-01-05"); await sp.fill("#qty", "240"); err = lambda: sp.inner_text("#qerr")
        await sp.click("#add"); check("Packets are asked for", "packets" in await err())
        await sp.fill("#bPack", "241"); await sp.click("#add"); check("Packets cannot be more than the pieces", "more than" in await err())
        await sp.fill("#bPack", "24"); await sp.click("#add"); check("The maker's name is asked for", "who produced" in await err())
        await sp.fill("#bBy", "Kamal Perera"); await sp.screenshot(path=f"{HERE}/screens/71_intake.png", full_page=True); await sp.click("#add")
        await sp.select_option("#pick", "NM1003"); check("Next item suggests the same name", await sp.input_value("#bBy") == "Kamal Perera" and await sp.locator("#byList option").count() == 1)
        await sp.fill("#bBatch", "lt-2"); await sp.fill("#bExp", "2099-01-05"); await sp.fill("#qty", "60"); await sp.fill("#bPack", "0"); await sp.fill("#bBy", "Nimal <b>Silva</b>"); await sp.click("#add")
        await sp.click("#save"); c = await sp.inner_text("#confirm"); check("Confirm box shows packets and names", all(x in c for x in ("24", "Kamal Perera", "Nimal <b>Silva</b>")))
        await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry.synced"); check("Saved entry shows packets and names", "Kamal Perera" in await sp.inner_text("#lastEntry"))
        await sp.goto(BASE + "#home"); await sp.click("text=Daily production report (print)"); await sp.wait_for_selector("#dPrint:not([disabled])")
        t = await sp.inner_text("#dOut"); check("Daily report lists today's production", "RK-2" in t and "24 packets" in t and "Kamal Perera" in t and "(6)" in t and "YDAY" not in t, t[:120])
        await sp.screenshot(path=f"{HERE}/screens/72_daily.png", full_page=True)

        async def paper(name):
            n = await sp.evaluate("window.__printed||0"); await sp.click("#dPrint"); assert await sp.evaluate("window.__printed") == n + 1
            await sp.emulate_media(media="print"); f = f"{HERE}/screens/{name}.pdf"; await sp.pdf(path=f, format="A4", prefer_css_page_size=True); await sp.emulate_media(media="screen")
            tx = " ".join(subprocess.run(["pdftotext", "-layout", f, "-"], capture_output=True, text=True).stdout.split())
            pages = int(next(x for x in subprocess.run(["pdfinfo", f], capture_output=True, text=True).stdout.splitlines() if x.startswith("Pages")).split()[1])
            return tx, pages
        tx, pages = await paper("daily_production")
        check("Paper: title, date, batch, quantity, packets, maker, stock and three signatures", all(x in tx for x in ("DAILY PRODUCTION REPORT", TODAY, "RK-2", "1,200", "120", "Kamal Perera", "Welipenna", "Prepared by", "Checked by", "Approved by")))
        check("Paper: one A4 page for a normal day, no app buttons", pages == 1 and "Print / Save" not in tx, pages)
        check("Unknown packets leave a line to write on, and no wrong total", await sp.locator("#printArea .dp-blank").count() >= 4)
        check("A name cannot put code on the page", await sp.locator("#printArea td b:text-is('Silva')").count() == 0)
        await sp.fill("#dd", YDAY); await sp.wait_for_selector(f"text=Production on {YDAY} (1)"); tx, _ = await paper("yesterday"); check("Another day can be printed", "YDAY" in tx and "RK-2" not in tx and "700" in tx)
        await sp.fill("#dd", TODAY); await sp.wait_for_selector(f"text=Production on {TODAY} (6)")

        await sctx.set_offline(True); await sp.goto(BASE + "#move-PRODUCTION"); await sp.wait_for_selector("#pick"); await sp.select_option("#pick", "NM1001")
        await sp.fill("#bBatch", "OFF-1"); await sp.fill("#bExp", "2099-01-05"); await sp.fill("#qty", "10"); await sp.fill("#bPack", "1"); await sp.fill("#bBy", "Kamal Perera"); await sp.click("#add"); await sp.click("#save"); await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry.pending")
        await sp.goto(BASE + "#daily"); await sp.wait_for_selector("#dPrint:not([disabled])"); t = await sp.inner_text("#dOut")
        check("Offline: the saved copy opens and says so", "No internet – this is the copy saved" in t and "RK-2" in t); check("…and warns about the entry still on the phone", "NOT in this report" in t)
        tx, _ = await paper("offline"); check("…the warning is on the paper too", "No internet" in tx and "NOT in this report" in tx)
        await sctx.set_offline(False); await sp.goto(BASE + "#home"); await sp.wait_for_timeout(800); await sp.goto(BASE + "#daily"); await sp.wait_for_selector("text=OFF-1"); check("Back online: the entry is in the report with its maker", "NOT in this report" not in await sp.inner_text("#dOut") and "(7)" in await sp.inner_text("#dOut"))

        _, ap = await phone("owner"); check("Admin has the button too", await ap.locator("text=Daily production report (print)").count() == 1)
        for u in ("manager1", "cashier1"):
            _, mp = await phone(u); seen = await mp.locator("text=Daily production report (print)").count(); await mp.goto(BASE + "#daily"); await mp.wait_for_selector("text=Hello"); check(f"{u}: no daily report", seen == 0 and await mp.locator("#dOut").count() == 0)
        # a busy day: 45 more lines must run on to more pages with nothing lost
        for i in range(45): prod(USERS["st"], [bt(1 + i % 8, f"BUSY-{i:02d}", qty=100, packets=10, produced_by="Kamal")])
        await sp.goto(BASE + "#home"); await sp.goto(BASE + "#daily"); await sp.wait_for_selector("text=BUSY-44"); tx, pages = await paper("busy")
        check("Busy day: every line is on the paper, headings repeat", all(f"BUSY-{i:02d}" in tx for i in range(45)) and pages >= 2 and tx.count("Batch No") >= 2, (pages, tx.count("Batch No")))
        check("No JavaScript errors", not errs, errs[:2] if errs else ""); await b.close()
    srv.shutdown()


USERS = {}


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal"); cas = signup("cashier1", "Sunethra")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER"), (cas, "CASHIER")): call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for en, si in (("Welipenna Branch", "වැලිපැන්න ශාඛාව"), ("Panadura Branch", "පානදුර ශාඛාව")): call(adm, "save_branch", {"name_en": en, "name_si": si, "active": True})
    for bc, en, si in (("NM1004", "Wine Drops", "වයින් ඩ්‍රොප්ස්"), ("NM1005", "Ganakatha Small", "ඤාණකතා කුඩා"), ("NM1006", "Ganakatha Large", "ඤාණකතා ලොකු"), ("NM1007", "Butter Cake", "බටර් කේක්"), ("NM1008", "Fruit Cake", "ෆෘට් කේක්")):
        call(adm, "add_product", {"barcode": bc, "name_en": en, "name_si": si})
    for _ in range(2): M.psql(DB, open(os.path.join(HERE, "..", "update_17_daily_production.sql"), encoding="utf-8").read())
    USERS["st"] = st; db_tests(adm, st, mgr, cas); asyncio.run(ui_tests())
    print(f"\nDaily production tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
