#!/usr/bin/env python3
"""Update 12 tests: Admin deletes staff sign-ins; other apps' sign-ups stay out of the staff list."""
import asyncio, json, os, sys, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8781, [], []
BASE = f"http://127.0.0.1:{PORT}/"


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail else ""))


def q(sql):
    return M.psql(DB, sql)


def db_tests():
    print("── Database rules")
    adm = signup("admin", "Thilina"); st = signup("stores", "Stores"); mgr = signup("manager", "Ranga")
    call(adm, "admin_update_staff", {"user_id": st, "role": "STOREKEEPER"})
    call(adm, "admin_update_staff", {"user_id": mgr, "role": "MANAGER"})
    # another app's sign-up (no username) must not become Stock staff
    other = M.psql(DB, """insert into auth.users(email, raw_user_meta_data) values ('x@snacks.invalid', '{"full_name":"maheesha"}') returning id;""")
    check("Snacks sign-up not added to Stock staff", q(f"select count(*) from nm.staff where user_id = '{other}'") == "0")
    temp = signup("temp", "Temp Person")
    check("Stock sign-up still added as PENDING", q(f"select role from nm.staff where user_id = '{temp}'") == "PENDING")

    ok, r = call(mgr, "admin_delete_staff", {"user_id": temp})
    check("Manager cannot delete", not ok and "FORBIDDEN" in r, r)
    ok, r = call(adm, "admin_delete_staff", {"user_id": adm})
    check("Admin cannot delete self", not ok and "own sign-in" in r, r)
    ok, r = call(adm, "admin_delete_staff", {"user_id": str(uuid.uuid4())})
    check("Unknown person -> NOT_FOUND", not ok and "NOT_FOUND" in r, r)
    ok, r = call(adm, "admin_delete_staff", {"user_id": "bad"})
    check("Bad id -> BAD_REQUEST", not ok and "BAD_REQUEST" in r, r)

    call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "PRODUCTION", "items": [{"barcode": "NM1001", "qty": 10}]})
    ok, r = call(adm, "admin_delete_staff", {"user_id": st})
    check("Person with stock entries cannot be deleted", not ok and "CONFLICT" in r and "Switch off" in r, r)
    check("…and is still there", q(f"select count(*) from nm.staff where user_id = '{st}'") == "1")

    ok, r = call(adm, "admin_delete_staff", {"user_id": temp})
    check("Admin deletes a person", ok and all(x["user_id"] != temp for x in r), r)
    check("Stock login removed (username free again)", q(f"select count(*) from auth.users where id = '{temp}'") == "0")
    temp2 = signup("temp", "Temp Again")
    check("Same username can be used again", q(f"select username from nm.staff where user_id = '{temp2}'") == "temp")

    # a Stock-listed person whose login has no Stock username (e.g. old Display account) – row removed, login kept
    disp = M.psql(DB, """insert into auth.users(email, raw_user_meta_data) values ('owner+display@gmail.com', '{}') returning id;""")
    M.psql(DB, f"insert into nm.staff(user_id, username, full_name, role) values ('{disp}', 'display', 'display', 'STOREKEEPER')")
    ok, r = call(adm, "admin_delete_staff", {"user_id": disp})
    check("Other-app login: removed from Stock list", ok and q(f"select count(*) from nm.staff where user_id = '{disp}'") == "0", r)
    check("…but the login itself is kept", q(f"select count(*) from auth.users where id = '{disp}'") == "1")
    ok, r = call(temp, "app_bootstrap", {})
    check("Deleted person cannot use the app", not ok, r)
    check("anon cannot run admin_delete_staff", q("select has_function_privilege('anon', 'public.admin_delete_staff(jsonb)', 'execute')") == "f")


async def ui_tests():
    print("── Phone screen (Admin → Staff)")
    srv, _ = M.serve(DB, PORT)
    async with async_playwright() as pw:
        br = await pw.chromium.launch(executable_path="/usr/bin/google-chrome", args=["--no-sandbox"])
        ctx = await br.new_context(viewport={"width": 412, "height": 900}, device_scale_factor=2)
        pg = await ctx.new_page(); pg.on("pageerror", lambda e: print("   [JS error]", e))
        await pg.goto(BASE)
        await pg.fill("input[name=u]", "admin"); await pg.fill("input[name=p]", "pw123456")
        await pg.click("#f button"); await pg.wait_for_selector("text=Hello")
        await pg.goto(BASE + "#admin-staff"); await pg.wait_for_timeout(1500)
        cards = pg.locator("[data-uid]")
        own = pg.locator("[data-uid]:has(span:has-text('@admin'))")
        check("No delete button on own card", await own.locator('[data-f="del"]').count() == 0)
        tc = pg.locator("[data-uid]:has(span:has-text('@temp'))")
        await tc.locator('[data-f="del"]').click()
        check("First tap asks to confirm", "Tap again" in await tc.locator('[data-f="del"]').inner_text())
        n0 = await cards.count()
        await tc.locator('[data-f="del"]').click(); await pg.wait_for_timeout(1200)
        left = await pg.locator("[data-uid]:has(span:has-text('@temp'))").count(); n1 = await cards.count()
        check("Second tap deletes", left == 0 and n1 == n0 - 1, f"left={left} n0={n0} n1={n1}")
        sc = pg.locator("[data-uid]:has(span:has-text('@stores'))")
        await sc.locator('[data-f="del"]').click(); await sc.locator('[data-f="del"]').click(); await pg.wait_for_timeout(1200)
        txt = await pg.locator("body").inner_text()
        check("Person with entries: clear message, still listed", "Switch off" in txt and await pg.locator("[data-uid]:has(span:has-text('@stores'))").count() == 1)
        await pg.screenshot(path=os.path.join(HERE, "shot_delete_staff.png"), full_page=True)
        await br.close()
    srv.shutdown()


if __name__ == "__main__":
    fresh_db()
    db_tests()
    asyncio.run(ui_tests())
    print(f"\n{len(PASS)} passed, {len(FAIL)} failed")
    sys.exit(1 if FAIL else 0)
