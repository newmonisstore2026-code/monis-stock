#!/usr/bin/env python3
"""v2.10 tests: Admin edits items (names + barcode) from the 'Add new item' list, makes a new barcode, prints a label;
   new items without a barcode get the next NM code."""
import asyncio, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8780, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


async def ui_tests():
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

        actx, ap = await phone("owner")
        await ap.goto(BASE + "#additem"); await ap.wait_for_selector("[data-edit]")
        check("Add new item screen shows the next automatic barcode (NM1004)", "NM1004" in await ap.inner_text("#ni"))
        check("Each item in the list has an Edit button", await ap.locator("[data-edit]").count() == 3)
        await ap.click("[data-edit='3']"); await ap.wait_for_selector(".itemEdit")
        await ap.fill(".itemEdit input[name=name_en]", "Lathara"); await ap.fill(".itemEdit input[name=name_si]", "ලැතර")
        await ap.fill(".itemEdit input[name=barcode]", "NM1001"); await ap.click(".itemEdit button:has-text('Save')"); await ap.wait_for_timeout(600)
        check("Barcode already used by another item is refused", "already used" in (await ap.inner_text("body")) and M.psql(DB, "select barcode from nm.products where id=3") == "NM1003")
        await ap.click(".itemEdit [data-newcode]")
        check("'Make a new barcode' fills the next free code", await ap.input_value(".itemEdit input[name=barcode]") == "NM1004")
        check("Label preview shows the new barcode", await ap.locator(".itemEdit [data-prev] svg rect").count() > 10)
        await ap.click(".itemEdit [data-print]")
        check("Label can be printed", await ap.evaluate("window.__printed") == 1)
        await ap.click(".itemEdit button:has-text('Save')"); await ap.wait_for_timeout(800)
        row = M.psql(DB, "select name_en||'|'||name_si||'|'||barcode from nm.products where id=3")
        check("Item saved with new name and barcode", row == "Lathara|ලැතර|NM1004", row)
        check("List shows the new barcode", "NM1004" in await ap.inner_text("#niList"))
        # new item without barcode gets next code
        await ap.goto(BASE + "#home"); await ap.goto(BASE + "#additem"); await ap.wait_for_selector("#ni")
        check("Next automatic code moves on (NM1005)", "NM1005" in await ap.inner_text("#ni"))
        await ap.fill("input[name=name_si]", "වයින් ඩ්‍රොප්ස්"); await ap.fill("input[name=name_en]", "Wine Drops")
        await ap.click("#niSave"); await ap.click("#niSave"); await ap.wait_for_selector("#niDone .label svg")
        check("New item without barcode gets NM1005 and a label", "NM1005" in await ap.inner_text("#niDone"))
        sctx, sp = await phone("stores")
        await sp.goto(BASE + "#additem"); await sp.wait_for_selector("#niList")
        check("Storekeeper can add items but not edit them", await sp.locator("[data-edit]").count() == 0)
        await b.close()
    srv.shutdown()


def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores")
    call(adm, "admin_update_staff", {"user_id": st, "role": "STOREKEEPER"})
    asyncio.run(ui_tests())
    print(f"\nEdit-item tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)


main()
