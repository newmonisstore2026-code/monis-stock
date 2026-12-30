#!/usr/bin/env python3
"""Update 14 tests: bag stock, taken off by production once, minimum level alert, home card."""
import asyncio, os, sys, uuid
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8781, [], []
BASE = f"http://127.0.0.1:{PORT}/"
# stand-ins for pg_net and Vault: calls are recorded, nothing is sent
STUB = """create schema net; create schema vault;
create table net.calls(id bigint generated always as identity primary key, url text, headers jsonb, body jsonb);
create table net._http_response(id bigint, status_code int);
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}', headers jsonb default '{}', timeout_milliseconds int default 5000)
 returns bigint language sql as $$ insert into net.calls(url, headers, body) values ($1, $4, $2) returning id $$;
create table vault.decrypted_secrets(name text, decrypted_secret text); insert into vault.decrypted_secrets values ('nm_bag_alert_v1', 'k');"""


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql): return M.psql(DB, sql)
def bag(u, action, pid=1, **k): return call(u, "bag_save", {"action": action, "product_id": pid, "request_id": str(uuid.uuid4()), **k})
def qty(pid=1): return int(q(f"select qty from nm.bags where product_id={pid}"))
def calls(): return int(q("select count(*) from net.calls"))
def prod(u, n, pid=1, rid=None, **k): return call(u, "post_movement", {"request_id": rid or str(uuid.uuid4()), "type": "PRODUCTION", "items": [{"product_id": pid, "qty": n}], **k})


def db_tests(adm, st, mgr):
    print("── Database rules")
    ok, r = prod(st, 10); check("Production without a bag stock works as before", ok and q("select count(*) from nm.bag_moves") == "0", r if not ok else "")
    check("Storekeeper cannot set up bags", not bag(st, "SETUP", qty=5, min_qty=1, pieces_per_bag=1)[0])
    ok, r = bag(adm, "SETUP", qty=15000, min_qty=2000, pieces_per_bag=1); check("Admin sets up 15,000 Boruwa bags", ok and qty() == 15000, r if not ok else "")
    check("Manager cannot add bags", not bag(mgr, "ADD", qty=5)[0])
    check("Manager does not get bag data", call(mgr, "app_bootstrap")[1]["bags"] == [])
    rid = str(uuid.uuid4()); prod(st, 500, rid=rid); check("Production of 500 takes 500 bags", qty() == 14500)
    ok, r = prod(st, 500, rid=rid); check("Same production sent twice takes bags once", ok and r["duplicate"] and qty() == 14500)
    call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "TRANSFER", "items": [{"product_id": 1, "qty": 50}]}); check("Sending stock on takes no bags", qty() == 14500)
    call(st, "bag_save", {"action": "ADD", "product_id": 1, "qty": 100, "request_id": rid}); call(st, "bag_save", {"action": "ADD", "product_id": 1, "qty": 100, "request_id": rid})
    check("Same 'add bags' sent twice counts once", qty() == 14600)
    check("No alert above the minimum", calls() == 0)
    prod(st, 12599); check("One bag above the minimum: still no alert", qty() == 2001 and calls() == 0)
    prod(st, 1); check("Exactly at the minimum: alert sent", qty() == 2000 and calls() == 1, q("select body from net.calls"))
    prod(st, 100); check("Further use does not repeat the alert", calls() == 1)
    check("Home data marks it low", call(st, "app_bootstrap")[1]["bags"][0]["low"] is True)
    q("update nm.bag_alerts set last_try = now() - interval '10 min'; insert into net._http_response values (1, 502); select 1")
    q("select nm.bag_alerts_send()"); check("Failed Telegram is tried again", calls() == 2)
    q("insert into net._http_response values (2, 200); update nm.bag_alerts set last_try = now() - interval '10 min'; select 1")
    q("select nm.bag_alerts_send()"); q("select nm.bag_alerts_send()"); check("Delivered Telegram is not sent again", calls() == 2 and q("select count(*) from nm.bag_alerts where sent_at is not null") == "1")
    bag(st, "ADD", qty=5000); check("Refill clears low", call(st, "app_bootstrap")[1]["bags"][0]["low"] is False)
    prod(st, 5000); check("Low again after a refill: new alert", calls() == 3)
    ok, r = prod(st, 3000); check("Production is not refused when bags run out", ok and qty() == -1100, qty())
    check("Storekeeper cannot correct the count", not bag(st, "COUNT", qty=5)[0])
    bag(adm, "COUNT", qty=9000); check("Admin corrects the count", qty() == 9000)
    bag(adm, "SETUP", pid=2, qty=100, min_qty=10, pieces_per_bag=10); prod(st, 95, pid=2); check("10 pieces per bag: 95 pieces use 10 bags", qty(2) == 90)
    for bad in ("-5", "1.5", "abc", ""): check(f"Refuses quantity '{bad}'", not bag(adm, "ADD", qty=bad)[0])
    with ThreadPoolExecutor(8) as ex: list(ex.map(lambda _: prod(st, 10), range(24)))
    check("24 productions at the same moment all counted", qty() == 9000 - 240, qty())
    check("History adds up to the balance", q("select sum(qty) from nm.bag_moves where product_id=1") == str(qty()))
    q("alter table net.calls rename to calls_x"); before = qty(); bag(adm, "SETUP", min_qty=8700, pieces_per_bag=1)
    ok, r = prod(st, 100); check("Telegram failure never stops production", ok and qty() == before - 100, r if not ok else "")
    q("alter table net.calls_x rename to calls"); q("select nm.bag_alerts_send()"); check("…and the alert goes out later", calls() == 4)
    bag(adm, "OFF", pid=2); prod(st, 95, pid=2); check("Switched-off bag is not used", qty(2) == 90)
    before = qty(); call(adm, "admin_master_reset", {"confirm": "RESET"}); check("Master reset keeps bag stock", qty() == before)
    n = calls(); stock = q("select sum(qty) from nm.stock")
    check("Storekeeper cannot reset bags", not call(st, "bag_reset", {"confirm": "RESET"})[0]); check("Reset needs the word RESET", not call(adm, "bag_reset", {})[0] and qty() == before)
    ok, r = call(adm, "bag_reset", {"confirm": "RESET"}); check("Bag reset: counts 0, types and minimum kept", ok and qty() == 0 and r["bags"][0]["min_qty"] == 8700, r)
    check("Bag reset sends no Telegram and leaves production stock", calls() == n and q("select sum(qty) from nm.stock") == stock)
    bag(st, "ADD", qty=9000); check("Refill after reset: no alert", calls() == n and qty() == 9000); prod(st, 300); check("Alert works again after a reset", calls() == n + 1)
    check("Phones cannot call internal functions or tables", q("select has_function_privilege('authenticated','nm.bag_alerts_send()','execute') or has_table_privilege('authenticated','nm.bags','select') or has_function_privilege('anon','public.bag_save(jsonb)','execute')") == "f")


async def ui_tests():
    print("── Phones (headless Chrome)")
    q("delete from nm.bag_alerts; delete from nm.bag_moves; delete from nm.bags; select 1")
    srv, _ = M.serve(DB, PORT); errs = []; os.makedirs(f"{HERE}/screens", exist_ok=True)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")
        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: errs.append(str(e)))
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello"); return ctx, pg
        async def save(pg):
            await pg.click("#bagSave"); await pg.wait_for_selector("#bagSure .card"); await pg.click("#bagSave"); await pg.wait_for_selector("#bagForm form", state="detached")
        actx, ap = await phone("owner")
        check("Bag Stock button on the Admin home", await ap.locator('a[href="#bags"]').count() == 1)
        await ap.click('a[href="#bags"]'); await ap.click("#newBag"); await ap.select_option("select[name=product_id]", "1")
        await ap.fill("input[name=qty]", "15000"); await ap.fill("input[name=min_qty]", "2000"); await save(ap)
        check("Admin adds 15,000 Boruwa bags on the phone", "15,000" in await ap.inner_text("#bagList") and qty() == 15000)
        sctx, sp = await phone("stores"); await sp.goto(BASE + "#bags"); await sp.wait_for_selector("[data-do=ADD]")
        check("Storekeeper can add but not change settings", await sp.locator("[data-do=SETUP],[data-do=COUNT],#newBag").count() == 0)
        await sp.click("[data-do=ADD]"); await sp.fill("input[name=qty]", "10"); await sp.wait_for_timeout(16500)
        check("Background sync does not wipe a half-filled form", await sp.input_value("input[name=qty]") == "10")
        await sctx.set_offline(True); await sp.click("#bagSave"); await sp.click("#bagSave"); await sp.wait_for_timeout(800)
        check("Offline add is refused clearly, form kept", "No internet" in await sp.inner_text("#toast") and qty() == 15000)
        await sctx.set_offline(False); await sp.click("#bagSave"); await sp.wait_for_selector("#bagForm form", state="detached"); check("Same add works when back online", qty() == 15010)
        async def make(n):
            await sp.goto(BASE + "#home"); await sp.goto(BASE + "#move-PRODUCTION"); await sp.wait_for_selector("#pick")
            await sp.select_option("#pick", "NM1001"); await sp.fill("#bBatch", "B1"); await sp.fill("#bExp", "2099-01-01"); await sp.fill("#qty", str(n)); await sp.fill("#bPack", "0"); await sp.fill("#bBy", "Kamal"); await sp.click("#add"); await sp.click("#save")
        await sctx.set_offline(True); await make(13500); t = await sp.inner_text("#confirm")
        check("Confirm box shows bags used and left", "13,500" in t and "1,510" in t, t); await sp.screenshot(path=f"{HERE}/screens/52_confirm.png")
        await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry"); check("Offline production: bags not yet taken", qty() == 15010)
        await sctx.set_offline(False); await sp.wait_for_timeout(3500); check("After sync, bags taken once", qty() == 1510)
        await sp.goto(BASE + "#home"); await sp.wait_for_selector("#lowBags"); check("Low bags at the top of the Storekeeper home", "1,510" in await sp.inner_text("#lowBags"))
        await ap.goto(BASE + "#home"); await ap.wait_for_selector("#lowBags"); check("Low bags at the top of the Admin home", "1,510" in await ap.inner_text("#lowBags"))
        await ap.screenshot(path=f"{HERE}/screens/50_home_low.png"); await ap.click("#lowBags"); await ap.wait_for_selector("#bagHist .card"); await ap.screenshot(path=f"{HERE}/screens/51_bags.png", full_page=True)
        check("Storekeeper has no reset button", await sp.goto(BASE + "#bags") is None or await sp.locator("#bagReset").count() == 0)
        await ap.click("#bagReset"); check("Reset button off until RESET is typed", await ap.is_disabled("#brBtn"))
        await ap.fill("#brTxt", "RESET"); await ap.screenshot(path=f"{HERE}/screens/53_reset.png"); await ap.click("#brBtn"); await ap.wait_for_selector("#bagForm form", state="detached")
        check("Admin resets bag stock on the phone", qty() == 0 and "2,000" in await ap.inner_text("#bagList"))
        mctx, mp = await phone("manager1"); check("Manager sees no bag button or card", await mp.locator('a[href="#bags"]').count() == 0)
        check("No JavaScript errors", not errs, errs); await b.close()
    srv.shutdown()


def main():
    fresh_db(); q(STUB + "select 1")
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal")
    for u, r in ((st, "STOREKEEPER"), (mgr, "MANAGER")): call(adm, "admin_update_staff", {"user_id": u, "role": r})
    for _ in range(2): M.psql(DB, open(os.path.join(HERE, "..", "update_14_bag_stock.sql")).read())
    db_tests(adm, st, mgr); asyncio.run(ui_tests())
    print(f"\nBag tests: {len(PASS)} passed, {len(FAIL)} failed"); sys.exit(1 if FAIL else 0)


main()
