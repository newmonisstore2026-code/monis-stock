#!/usr/bin/env python3
"""End-to-end test of the PWA in headless Chrome: separate phone-sized browser profiles act as
the Storekeeper's phone, the Manager's phone, and the Admin's tablet, against real Postgres.
Covers: sign-up & approval, barcode lookup, transfer, balance on the second device, partial
collection, offline save -> close app -> reopen with server DOWN -> reconnect -> syncs once,
lost-reply duplicate, offline conflict -> review, Admin report."""
import asyncio
import json
import os
import re
import sys
import time
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB  # noqa: E402
from playwright.async_api import async_playwright, expect  # noqa: E402

PORT = 8765
BASE = f"http://127.0.0.1:{PORT}/"
SHOTS = os.path.join(HERE, "screens")
PASS, FAIL = [], []


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql, **v):
    return M.psql(DB, sql, **v)


def lk_now():
    return datetime.now(timezone(timedelta(hours=5, minutes=30)))


async def phone(browser, name):
    ctx = await browser.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True,
                                    has_touch=True, service_workers="allow")
    page = await ctx.new_page()
    page.on("pageerror", lambda e: print(f"   [{name} JS error] {e}"))
    return ctx, page


async def signup(page, full, user, pw="secret123"):
    await page.goto(BASE)
    await page.click("#swap")
    await page.fill("input[name=n]", full)
    await page.fill("input[name=u]", user)
    await page.fill("input[name=p]", pw)
    await page.click("#f button")


async def scan_add(page, code, qty):
    await page.fill("#code", code)
    await page.press("#code", "Enter")
    await page.wait_for_selector("#qty")
    await page.fill("#qty", str(qty))
    if await page.locator("#bBatch").count():  # v2.5: Mini Store bill needs batch, dates and rack size
        await page.fill("#bBatch", "B-" + code); await page.fill("#bExp", "2099-12-31")
        if await page.locator("#bPack").count(): await page.fill("#bPack", "1"); await page.fill("#bBy", "Kamal")
        if await page.locator("#bRack").count():
            await page.fill("#bRack", "50")
    await page.click("#add")


async def save(page):
    await page.click("#save")  # shows confirmation
    await page.click("#save")  # confirm & save
    await page.wait_for_selector("#lastEntry .entry")
    return (await page.inner_text("#lastEntry .entry .st")).strip()


async def balances(page, expect=None, wait=6.0):
    """Open the home screen and read the balance table (waiting up to `wait` s for `expect`)."""
    await page.goto(BASE + "#home")
    if await page.is_visible("#refresh") and await page.evaluate("navigator.onLine"):
        await page.click("#refresh")  # the ↻ button, as staff would tap it
    end = time.time() + wait
    while True:
        await page.wait_for_selector("table")
        rows = await page.eval_on_selector_all("table tr", "rs => rs.slice(1).map(r => [...r.querySelectorAll('td.n')].map(td => +td.innerText))")
        b = {"PRODUCTION": [r[0] for r in rows[:3]], "MINI": [r[1] for r in rows[:3]], "SHOP": [r[2] for r in rows[:3]]}
        if expect is None or all(b[k] == v for k, v in expect.items()) or time.time() > end:
            return b
        await page.wait_for_timeout(250)


async def main():
    os.makedirs(SHOTS, exist_ok=True)
    fresh_db()
    srv, st = M.serve(DB, PORT)
    async with async_playwright() as p:
        browser = await p.chromium.launch(executable_path="/usr/bin/google-chrome")
        actx, admin = await phone(browser, "admin")
        sctx, store = await phone(browser, "storekeeper")
        mctx, mgr = await phone(browser, "manager")

        print("── Setup: sign-ups and Admin approval")
        await signup(admin, "Owner Admin", "owner")
        await admin.wait_for_selector("text=Reports")
        check("First account is the Admin", True)
        await signup(store, "Kamal Perera", "store1")
        await store.wait_for_selector("text=Waiting for approval")
        await signup(mgr, "Nimal Silva", "manager1")
        await mgr.wait_for_selector("text=Waiting for approval")
        check("New staff wait for approval", True)
        await admin.goto(BASE + "#admin-staff")
        for user, role in (("store1", "STOREKEEPER"), ("manager1", "MANAGER")):
            card = admin.locator("[data-uid]", has_text="@" + user)
            await card.locator('select[data-f="role"]').select_option(role)
            await admin.wait_for_timeout(700)
        roles = dict(r.split("|") for r in q("select string_agg(username||'|'||role, ',') from nm.staff;").split(","))
        check("Admin gave roles from the Staff screen", roles["store1"] == "STOREKEEPER" and roles["manager1"] == "MANAGER", roles)
        await store.click("#chk"); await store.wait_for_selector("text=Production intake")
        await mgr.click("#chk"); await mgr.wait_for_selector("text=Collect for Main Shop")
        sw = await store.evaluate("navigator.serviceWorker.ready.then(r => !!r.active)")
        check("App installed its offline service worker", sw)

        print("── Device 1 (Storekeeper): scan → Production Store, then send to Mini Store")
        await store.goto(BASE + "#move-PRODUCTION")
        await scan_add(store, "NM1001", 100)
        found = await store.inner_text("#lines")
        check("Barcode NM1001 looked up as බොරුව / Boruwa", "බොරුව" in found and "Boruwa" in found)
        await scan_add(store, "NM1002", 100); await scan_add(store, "NM1003", 100)
        check("Production intake saved & synced", "Synced" in await save(store))
        await store.goto(BASE + "#move-TRANSFER")
        await scan_add(store, "NM1001", 25); await scan_add(store, "NM1002", 50); await scan_add(store, "NM1003", 10)
        check("Transfer to Mini Store saved & synced", "Synced" in await save(store))
        await store.screenshot(path=f"{SHOTS}/1_storekeeper_transfer.png", full_page=True)

        print("── Device 2 (Manager): sees new balance, collects part")
        b = await balances(mgr, {"MINI": [25, 50, 10]})
        check("Manager's phone shows Mini Store 25 / 50 / 10", b["MINI"] == [25, 50, 10], b)
        await mgr.goto(BASE + "#move-COLLECTION")
        await mgr.fill("#code", "NM1002"); await mgr.press("#code", "Enter")
        await mgr.fill("#qty", "60"); await mgr.click("#add")
        err = await mgr.inner_text("#qerr")
        check("Cannot take 60 Rusk when 50 are available", "Only 50 available" in err, err)
        await mgr.fill("#qty", "10"); await mgr.click("#add")
        await scan_add(mgr, "NM1001", 10); await scan_add(mgr, "NM1003", 10)
        await mgr.fill("#note", "Counted at Mini Store for evening counter")
        check("Collection saved & synced", "Synced" in await save(mgr))
        await mgr.screenshot(path=f"{SHOTS}/2_manager_collection.png", full_page=True)
        b = await balances(mgr, {"MINI": [15, 40, 0], "SHOP": [10, 10, 10]})
        check("Remaining: Production 75/50/90, Mini 15/40/0, Shop 10/10/10",
              b == {"PRODUCTION": [75, 50, 90], "MINI": [15, 40, 0], "SHOP": [10, 10, 10]}, b)

        print("── Offline save → close app → reopen with NO server → reconnect")
        await mctx.set_offline(True)
        srv.shutdown(); srv.server_close()          # the server is completely unreachable now
        await mgr.goto(BASE + "#move-COLLECTION")   # page served by the service worker
        await mgr.wait_for_selector("#code")
        await scan_add(mgr, "NM1001", 5)
        await mgr.fill("#note", "Offline test - taken during power cut")
        t_saved = lk_now()
        status = await save(mgr)
        check("Saved while offline → shown as Pending", "Pending" in status, status)
        net = await mgr.inner_text("#netbar")
        check("Offline bar shows 1 pending", "Offline" in net and "1 pending" in net, net.replace("\n", " "))
        b = await balances(mgr, {"MINI": [10, 40, 0]}, 2)
        check("Offline balance already shows Mini Boruwa 10 (15 − 5 pending)", b["MINI"][0] == 10, b)
        await mgr.screenshot(path=f"{SHOTS}/3_offline_pending.png", full_page=True)
        await mgr.close()                            # close the app
        mgr = await mctx.new_page()                  # reopen it, still offline, server still down
        mgr.on("pageerror", lambda e: print("   [manager JS error]", e))
        await mgr.goto(BASE)
        await mgr.wait_for_selector("text=Collect for Main Shop", timeout=10000)
        check("App reopened with no internet and no server", True)
        await mgr.goto(BASE + "#entries")
        await mgr.wait_for_selector(".entry")
        txt = await mgr.inner_text("main")
        check("Pending entry is still on the phone after close/reopen", "Pending" in txt and "Offline test" in txt)
        srv, st = M.serve(DB, PORT, st)              # internet back
        await mctx.set_offline(False)
        await mgr.wait_for_selector(".entry .st.pending", state="detached", timeout=20000)
        check("Entry synced automatically when the connection returned", True)
        n = q("select count(*) from nm.movements where note like 'Offline test%';")
        check("Offline entry is on the server exactly once", n == "1", n)
        row = json.loads(q("select json_build_object('lk', nm.lk(saved_at), 'off', was_offline, 'who', staff_name)::text from nm.movements where note like 'Offline test%';"))
        saved = datetime.strptime(row["lk"], "%Y-%m-%d %H:%M:%S").replace(tzinfo=t_saved.tzinfo)
        check("It keeps the Sri Lanka time it was saved, user Nimal Silva, marked offline",
              abs((saved - t_saved).total_seconds()) < 90 and row["off"] and row["who"] == "Nimal Silva", row)
        await mgr.screenshot(path=f"{SHOTS}/4_synced.png", full_page=True)

        print("── Lost reply (server saved it, phone never heard back) → retry counts once")
        st.drop_next_post = 2  # Chrome itself retries a reset connection once
        await store.goto(BASE + "#move-TRANSFER")
        await scan_add(store, "NM1003", 5)
        n0 = len(st.calls)
        await save(store)
        await store.goto(BASE + "#entries")
        await store.click("#syncNow")
        await store.wait_for_selector("text=Already on server", timeout=20000)
        sent = [c for c in st.calls[n0:] if c[0] == "post_movement"]
        rids = {c[2]["request_id"] for c in sent}
        check("Phone re-sent the same entry after the lost reply and was told 'Already on server'",
              len(sent) >= 2 and len(rids) == 1, f"{len(sent)} sends, {len(rids)} entry ID")
        rid_count = q("select count(*) from nm.movements m join nm.movement_items i on i.movement_id=m.id where m.type='TRANSFER' and i.qty=5;")
        lt = q("select qty from nm.stock where location_id=1 and product_id=3;")
        check("Retry recognised as duplicate: one record, Layer Thara Production 85", rid_count == "1" and lt == "85", (rid_count, lt))

        print("── Two phones, same stock: offline entry is flagged for review")
        s2ctx, store_b = await phone(browser, "storekeeper-2nd-phone")
        await store_b.goto(BASE); await store_b.fill("input[name=u]", "store1"); await store_b.fill("input[name=p]", "secret123")
        await store_b.click("#f button"); await store_b.wait_for_selector("text=Production intake")
        await sctx.set_offline(True)
        await store.goto(BASE + "#move-TRANSFER")
        await scan_add(store, "NM1001", 70)
        check("Phone 1 offline: transfer 70 Boruwa kept as Pending", "Pending" in await save(store))
        await store_b.goto(BASE + "#move-TRANSFER")
        await scan_add(store_b, "NM1001", 60)
        check("Phone 2 online: transfer 60 Boruwa posted", "Synced" in await save(store_b))
        await sctx.set_offline(False)
        await store.goto(BASE + "#entries")
        await store.wait_for_selector(".entry .st.review", timeout=20000)
        msg = await store.inner_text(".entry.review")
        check("Phone 1's entry is flagged 'Needs attention – Admin review', not posted", "already used by another device" in msg)
        await store.screenshot(path=f"{SHOTS}/5_needs_review.png", full_page=True)
        prod = q("select qty from nm.stock where location_id=1 and product_id=1;")
        check("Production Boruwa = 15 (only the 60 was applied)", prod == "15", prod)

        print("── Admin report")
        await admin.goto(BASE + "#admin-report")
        await admin.wait_for_selector("#out table")
        rep = await admin.inner_text("#out")
        check("Report lists the review entry for the Admin", "Needs review (1)" in rep)
        check("Report rows show user, note, offline marker", "Nimal Silva" in rep and "Offline test - taken during power cut" in rep and "offline, synced" in rep)
        times = re.findall(r"\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}", rep)
        check("Times shown in Sri Lanka time", bool(times) and times[0][:10] == lk_now().strftime("%Y-%m-%d"), times[:2])
        await admin.screenshot(path=f"{SHOTS}/6_admin_report.png", full_page=True)
        card = admin.locator("[data-mid]")
        await card.locator("input[data-pid]").fill("15")
        await card.locator('button[data-res="POST"]').click()
        await admin.wait_for_selector("text=Needs review", state="detached", timeout=10000)
        prod, mini = q("select qty from nm.stock where location_id=1 and product_id=1;"), q("select qty from nm.stock where location_id=2 and product_id=1;")
        check("Admin posted the 15 that exist: Production 0, Mini 85", (prod, mini) == ("0", "85"), (prod, mini))
        await store.goto(BASE + "#entries"); await store.click("#syncNow"); await store.wait_for_timeout(500)

        print("── Admin manages products")
        await admin.goto(BASE + "#admin-products")
        await admin.fill("#np input[name=name_en]", "Fish Bun"); await admin.fill("#np input[name=name_si]", "මාළු බනිස්")
        await admin.fill("#np input[name=barcode]", "NM1004"); await admin.click("#np button")
        await admin.wait_for_selector("text=NM1004")
        check("New product + barcode label created", await admin.locator(".label svg").count() == 4)
        await admin.screenshot(path=f"{SHOTS}/7_products.png", full_page=True)
        await browser.close()
    srv.shutdown()
    print(f"\nTwo-device tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


if __name__ == "__main__":
    asyncio.run(main())
