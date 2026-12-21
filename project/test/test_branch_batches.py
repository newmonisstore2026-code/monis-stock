#!/usr/bin/env python3
"""Update 13 tests: choose a Production Store batch per item on a branch bill; item tokens print under the branch bill."""
import asyncio, os, re, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8783, [], []
BASE = f"http://127.0.0.1:{PORT}/"
os.makedirs(os.path.join(HERE, "screens"), exist_ok=True)


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql):
    return M.psql(DB, sql)


def mv(uid, typ, items, **kw):
    return call(uid, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": items, **kw})


def setup():
    adm = signup("admin", "Thilina"); st = signup("stores", "Stores")
    call(adm, "admin_update_staff", {"user_id": st, "role": "STOREKEEPER"})
    _, r = call(adm, "save_branch", {"name_en": "Welipenna", "name_si": "වැලිපැන්න"})
    wel = next(b for b in r["branches"] if b["name_en"] == "Welipenna")["code"]
    ok, r = mv(st, "PRODUCTION", [{"barcode": "NM1001", "qty": 300}, {"barcode": "NM1002", "qty": 100}],
               batches=[{"product_id": 1, "batch_no": "B1221", "mfd": "2026-12-21", "exp": "2027-01-04"},
                        {"product_id": 2, "batch_no": "R1221", "mfd": "2026-12-21", "exp": "2027-02-01"}])
    assert ok, r
    return adm, st, wel


def db_tests(st, wel):
    print("── Database rules")
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 50}, {"barcode": "NM1002", "qty": 10}], destination=wel, driver="S",
               bill_no="BR261221-AAAA", batches=[{"product_id": 1, "batch_no": "b1221", "mfd": "2026-12-21", "exp": "2027-01-04", "rack_size": 20}])
    check("Branch bill with a batch for one item is saved", ok and r["status"] == "POSTED", r)
    b = q("select batch_no||'|'||mfd||'|'||exp||'|'||coalesce(rack_size::text,'-') from nm.movement_batches mb join nm.movements m on m.id = mb.movement_id where m.bill_no = 'BR261221-AAAA'")
    check("Batch, dates and per-token size stored (batch in capitals)", b == "B1221|2026-12-21|2027-01-04|20", b)
    items = {i["product_id"]: i for i in r["movement"]["items"]}
    check("Bill items carry the batch (and the other item none)", items[1].get("batch_no") == "B1221" and not items[2].get("batch_no"), items)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 5}], destination=wel, driver="S", bill_no="BR261221-BBBB")
    check("Branch bill without batches still works", ok and r["status"] == "POSTED", r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 5}], destination=wel, driver="S", bill_no="BR261221-CCCC",
               batches=[{"product_id": 2, "batch_no": "X", "mfd": "2026-12-21", "exp": "2027-01-04"}])
    check("Batch for an item not on the bill refused", not ok and "not on the bill" in r, r)
    ok, r = mv(st, "DISPATCH", [{"barcode": "NM1001", "qty": 5}], destination=wel, driver="S", bill_no="BR261221-DDDD",
               batches=[{"product_id": 1, "batch_no": "X", "mfd": "2027-02-01", "exp": "2027-01-04"}])
    check("Expiry before manufacture refused", not ok and "before the manufacture" in r, r)
    check("Stock moved correctly (300-50-5 in Production)", q("select qty from nm.stock where product_id = 1 and location_id = (select id from nm.locations where code = 'PRODUCTION')") == "245")


async def ui_tests(wel):
    print("── Phone (headless Chrome)")
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")
        ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
        sp = await ctx.new_page(); errs = []; sp.on("pageerror", lambda e: errs.append(str(e)))
        await sp.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
        await sp.goto(BASE); await sp.fill("input[name=u]", "stores"); await sp.fill("input[name=p]", "pw123456")
        await sp.click("#f button"); await sp.wait_for_selector("text=Hello")
        await sp.goto(BASE + "#branchbill"); await sp.wait_for_selector("#bbSrc")
        await sp.select_option("#bbBranch", wel); await sp.fill("#bbDriver", "Sunil")
        await sp.fill("#code", "NM1001"); await sp.press("#code", "Enter")
        await sp.wait_for_selector("#bbRows select[data-b]")
        opts = await sp.locator("#bbRows select[data-b] option").all_inner_texts()
        check("Batch list shows the Production batch with dates", any("B1221" in o and "2027-01-04" in o for o in opts), opts)
        await sp.select_option("#bbRows select[data-b]", "B1221")
        check("Chosen batch shown under the item", "B1221" in await sp.inner_text("#bbRows"))
        await sp.fill("#bbRows input[data-i='0']", "45"); await sp.press("#bbRows input[data-i='0']", "Tab")
        await sp.fill("#bbRows input[data-k='0']", "20"); await sp.press("#bbRows input[data-k='0']", "Tab")
        await sp.wait_for_timeout(300)
        check("Per token 20 for 45 pcs → 3 tokens", "3 token(s)" in await sp.inner_text("#bbRows"), await sp.inner_text("#bbRows"))
        await sp.fill("#code", "NM1002"); await sp.press("#code", "Enter")
        await sp.wait_for_selector("#bbRows input[data-i='1']")
        await sp.fill("#bbRows input[data-i='1']", "10")
        check("Quantity kept after choosing batch", await sp.input_value("#bbRows input[data-i='0']") == "45")
        await sp.click("#save")
        check("Confirm shows the batch", "batch B1221" in await sp.inner_text("#confirm"))
        await sp.click("#save"); await sp.wait_for_selector("#lastEntry .entry")
        await sp.wait_for_function("document.querySelector('#lastEntry .entry').innerText.includes('Synced')", timeout=20000)
        card = await sp.inner_text("#lastEntry .entry")
        bill = re.search(r"BR\d{6}-[A-Z0-9]{4}", card).group(0)
        bt = q(f"select batch_no||'|'||coalesce(rack_size::text,'-') from nm.movement_batches mb join nm.movements m on m.id = mb.movement_id where m.bill_no = '{bill}'")
        check("Saved on the server with batch and per-token size", bt == "B1221|20", bt)
        check("Print button mentions item tokens", "item tokens" in card, card)
        await sp.click("#lastEntry [data-act=print]")
        pa = await sp.inner_text("#printArea")
        check("Bill shows batch, MFD and EXP columns", all(x in pa for x in ("Batch No", "B1221", "2026-12-21", "2027-01-04")))
        toks = await sp.locator("#printArea .tk").all_inner_texts()
        check("Tokens printed under the bill: 3 Boruwa (20+20+5) + 1 Rusk (10)", len(toks) == 4, len(toks))
        check("Token has batch, qty, token no, branch, bill",
              any(all(x in t for x in ("B1221", "20 pcs", "1 of 3", "Welipenna", bill)) for t in toks) and any("5 pcs" in t and "3 of 3" in t for t in toks), toks[:2])
        check("Rusk token without batch shows its qty", any("Rusk" in t and "10 pcs" in t and "1 of 1" in t for t in toks))
        check("Token shows date & time, from → to and who sent it",
              all(("Production Store" in t and "Stores" in t and "2026-" in t) for t in toks), toks[0])
        await sp.emulate_media(media="print")
        box = await sp.evaluate("""() => { document.body.classList.add('print-note'); const ts = [...document.querySelectorAll('#printArea .tk-br')].map(x => x.getBoundingClientRect());
            return {w: ts[0].width, h: ts[0].height, gap: ts[1].left - ts[0].right, perRow: ts.filter(r => Math.abs(r.top - ts[0].top) < 1).length}; }""")
        mm = 25.4 / 96
        check("Token is 2.5 in × 2.5 in, 2 columns, 1 cm gap", abs(box["w"] * mm - 63.5) < 0.6 and abs(box["h"] * mm - 63.5) < 0.6 and box["perRow"] == 2 and abs(box["gap"] * mm - 10) < 0.6, box)
        await sp.emulate_media(media="screen")
        await sp.emulate_media(media="print")
        await sp.evaluate("document.body.classList.add('print-note')")
        await sp.pdf(path=f"{HERE}/screens/branch_bill_tokens.pdf", format="A4", print_background=True)
        await sp.emulate_media(media="screen")
        # Admin reprint from the server (Bills dashboard data) gives the same tokens
        await ctx.close()
        actx = await b.new_context(viewport={"width": 390, "height": 844}, is_mobile=True); ap = await actx.new_page()
        await ap.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
        await ap.goto(BASE); await ap.fill("input[name=u]", "admin"); await ap.fill("input[name=p]", "pw123456")
        await ap.click("#f button"); await ap.wait_for_selector("text=Hello")
        await ap.goto(BASE + "#admin-bills"); await ap.wait_for_selector("[data-bill]")
        await ap.locator("[data-bill]", has_text=bill).click(); await ap.click("#bPrint")
        atoks = await ap.locator("#printArea .tk").all_inner_texts()
        check("Admin reprint has the same 4 tokens and batch", len(atoks) == 4 and any("B1221" in t and "1 of 3" in t for t in atoks), len(atoks))
        check("No JavaScript errors", not errs, errs)
        await b.close()
    srv.shutdown()


if __name__ == "__main__":
    fresh_db()
    adm, st, wel = setup()
    db_tests(st, wel)
    asyncio.run(ui_tests(wel))
    print(f"\nBranch batch tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)
