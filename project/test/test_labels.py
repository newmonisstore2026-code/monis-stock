#!/usr/bin/env python3
"""Update 4 test: A4 barcode label sheets (3in x 1.4in labels, 2 columns, 1 cm gap, 14 per page), printed to a real PDF."""
import asyncio, os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8772, [], []
BASE = f"http://127.0.0.1:{PORT}/"
MM = 96 / 25.4  # CSS px per mm


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


async def main():
    fresh_db()
    adm = signup("owner", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager1", "Nimal")
    call(adm, "admin_update_staff", {"user_id": st, "role": "STOREKEEPER"})
    call(adm, "admin_update_staff", {"user_id": mgr, "role": "MANAGER"})
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True)
            pg = await ctx.new_page(); pg.on("pageerror", lambda e: print("   [JS error]", e))
            await pg.add_init_script("window.print = () => { window.__printed = (window.__printed||0) + 1; };")
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456")
            await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
            return pg

        mp = await phone("manager1")
        check("Manager does not get the labels screen", not await mp.is_visible("text=Barcode labels"))
        ap = await phone("owner")
        check("Admin home has 'Barcode labels (A4)'", await ap.is_visible("text=Barcode labels (A4)"))
        sp = await phone("stores")
        await sp.click("text=Barcode labels (A4)"); await sp.wait_for_selector("#lbAll1")
        await sp.click("#lbAll1")
        check("All items × 1 → 3 labels on 1 page", await sp.locator(".lbl").count() == 3 and await sp.locator(".a4").count() == 1)
        await sp.click('[data-page="1"]')
        n, pages = await sp.locator(".lbl").count(), await sp.locator(".a4").count()
        check("One item, full page → 14 Boruwa labels", n == 14 and pages == 1, (n, pages))
        await sp.click('[data-plus="2"]'); await sp.click('[data-plus="2"]')
        check("Mixing items: 14 + 2 Rusk → 16 labels on 2 pages", await sp.locator(".lbl").count() == 16 and await sp.locator(".a4").count() == 2)
        await sp.screenshot(path=f"{HERE}/screens/12_labels_screen.png", full_page=True)
        await sp.click("#lbPrint")
        check("Print / Save as PDF opened", await sp.evaluate("window.__printed") == 1)

        # measure in print layout (real size)
        await sp.evaluate("document.body.classList.add('print-labels')")
        await sp.emulate_media(media="print")
        box = await sp.evaluate("""() => { const l=[...document.querySelectorAll('.lbl')].slice(0,3).map(e=>e.getBoundingClientRect());
            return {w:l[0].width,h:l[0].height,gap:l[1].left-l[0].right,row:l[2].top-l[0].bottom}; }""")
        check("Label is 3 in × 1.4 in (76.2 × 35.6 mm)", abs(box["w"] / MM - 76.2) < 0.3 and abs(box["h"] / MM - 35.56) < 0.3,
              f'{box["w"]/MM:.1f} × {box["h"]/MM:.1f} mm')
        check("Gap between the 2 columns is 1 cm", abs(box["gap"] / MM - 10) < 0.3, f'{box["gap"]/MM:.1f} mm')
        last = await sp.evaluate("() => { const a=document.querySelector('.a4'); const l=[...a.querySelectorAll('.lbl')].pop(); return l.getBoundingClientRect().bottom - a.getBoundingClientRect().top; }")
        check("7 rows fit inside the A4 page (297 mm)", last / MM < 297, f'{last/MM:.1f} mm')
        pdf = f"{HERE}/screens/barcode_labels_sample.pdf"
        await sp.pdf(path=pdf, prefer_css_page_size=True, print_background=True)
        raw = open(pdf, "rb").read()
        pc = raw.count(b"/Type /Page") - raw.count(b"/Type /Pages")
        check("Real PDF made: 2 A4 pages", pc == 2 and b"594.9" in raw, f"{pc} pages")
        await sp.screenshot(path=f"{HERE}/screens/13_labels_print.png", full_page=False, clip={"x": 0, "y": 0, "width": 794, "height": 1123})
        await b.close()
    srv.shutdown()
    print(f"\nLabel tests: {len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)

asyncio.run(main())
