#!/usr/bin/env python3
"""Update 2 test: Storekeeper adds a new item on the phone, then records production with it."""
import asyncio, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8767, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


async def main():
    fresh_db()
    for f in ("update_2_add_items.sql",):  # also prove the update script runs on an existing database
        M.psql(DB, open(os.path.join(HERE, "..", f)).read())
    admin = signup("owner", "Thilina")
    store = signup("stores", "Stores")
    mgr = signup("manager1", "Nimal")
    call(admin, "admin_update_staff", {"user_id": store, "role": "STOREKEEPER"})
    call(admin, "admin_update_staff", {"user_id": mgr, "role": "MANAGER"})
    ok, r = call(mgr, "add_product", {"name_en": "Cake", "name_si": "කේක්"})
    check("Manager cannot add items", not ok, r)
    srv, st = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")
        ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
        pg = await ctx.new_page()
        pg.on("pageerror", lambda e: print("   [JS error]", e))
        await pg.goto(BASE)
        await pg.fill("input[name=u]", "stores"); await pg.fill("input[name=p]", "pw123456")
        await pg.click("#f button"); await pg.wait_for_selector("text=Add new item")
        check("Storekeeper home shows 'Add new item'", True)
        await pg.click("text=Add new item")
        await pg.fill("input[name=name_si]", "මාළු බනිස්"); await pg.fill("input[name=name_en]", "Fish Bun")
        await pg.click("#niSave"); await pg.click("#niSave")
        await pg.wait_for_selector("#niDone .label svg")
        done = await pg.inner_text("#niDone")
        check("Item added with a new barcode NM1004 and a label", "NM1004" in done, done.replace("\n", " ")[:80])
        await pg.screenshot(path=f"{HERE}/screens/8_add_item.png", full_page=True)
        await pg.fill("input[name=name_si]", "x"); await pg.fill("input[name=name_en]", "fish bun")
        await pg.click("#niSave")
        toast = await pg.inner_text("#toast")
        check("Same item cannot be added twice", "Already in the list" in toast, toast)
        # unknown barcode while recording production -> add it as a new item
        await pg.goto(BASE + "#move-PRODUCTION")
        await pg.fill("#code", "4791234567890"); await pg.press("#code", "Enter")
        await pg.click("#addNew"); await pg.wait_for_selector("#nbc")
        check("Unknown barcode → 'Add as a new item' fills in the scanned code",
              await pg.input_value("#nbc") == "4791234567890")
        await pg.fill("input[name=name_si]", "කිඹුල් බනිස්"); await pg.fill("input[name=name_en]", "Kimbula Bun")
        await pg.click("#niSave"); await pg.click("#niSave"); await pg.wait_for_selector("#niDone .label svg")
        await pg.click("text=Record production now")
        await pg.fill("#code", "4791234567890"); await pg.press("#code", "Enter")
        await pg.fill("#bBatch", "KB-1"); await pg.fill("#bExp", "2099-12-31"); await pg.fill("#bPack", "1"); await pg.fill("#bBy", "Kamal")
        await pg.fill("#qty", "40"); await pg.click("#add")
        await pg.click("#save"); await pg.click("#save"); await pg.wait_for_selector("#lastEntry .entry")
        st_ = await pg.inner_text("#lastEntry .st")
        q = M.psql(DB, "select qty from nm.stock s join nm.products p on p.id=s.product_id where p.barcode='4791234567890' and s.location_id=1;")
        check("New item used straight away: 40 Kimbula Bun into Production Store", "Synced" in st_ and q == "40", (st_, q))
        by = M.psql(DB, "select string_agg(created_by_name, ',') from nm.products where created_by_name is not null;")
        check("Admin can see who added the items", by == "Stores,Stores", by)
        await b.close()
    srv.shutdown()
    print(f"\nAdd-item tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)

asyncio.run(main())
