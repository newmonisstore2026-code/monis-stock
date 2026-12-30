#!/usr/bin/env python3
"""Update 18 tests: delete a wrong bill or entry with the Admin's approval; the stock goes back exactly."""
import asyncio, json, os, random, subprocess, sys, threading, uuid
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mock_supabase as M  # noqa: E402
from test_database import fresh_db, DB, signup, call  # noqa: E402
from playwright.async_api import async_playwright  # noqa: E402

PORT, PASS, FAIL = 8791, [], []
BASE = f"http://127.0.0.1:{PORT}/"
ALL = {"from": "2020-01-01", "to": "2099-12-31"}


def check(name, cond, detail=""):
    (PASS if cond else FAIL).append(name)
    print(("  ✅ " if cond else "  ❌ ") + name + (f"  [{detail}]" if detail and not cond else ""))


def q(sql): return M.psql(DB, sql)
def stock(): return json.loads(q("select coalesce(jsonb_object_agg(l.code || ':' || p.barcode, s.qty order by l.id, p.id), '{}') from nm.stock s join nm.locations l on l.id = s.location_id join nm.products p on p.id = s.product_id where s.qty <> 0"))


def mv(u, typ, items, **k):
    ok, r = call(u, "post_movement", {"request_id": str(uuid.uuid4()), "type": typ, "items": [{"barcode": b, "qty": n} for b, n in items], **k}); assert ok, r
    return r["movement"]["id"]


def ledger():  # stock worked out again from the entries that count (returned Expired / Damaged go to Returns)
    return json.loads(q("""select coalesce(jsonb_object_agg(k, n) filter (where n <> 0), '{}') from (select l.code || ':' || p.barcode k, sum(x.q) n from (
        select m.from_location_id loc, mi.product_id, -mi.qty q from nm.movements m join nm.movement_items mi on mi.movement_id = m.id where m.status = 'POSTED' and m.from_location_id is not null
        union all select case when m.type = 'RECEIPT' and mr.reason in ('EXPIRED','DAMAGED') then 6 else m.to_location_id end, mi.product_id, mi.qty
          from nm.movements m join nm.movement_items mi on mi.movement_id = m.id left join nm.movement_reasons mr on mr.movement_id = m.dispatch_id and mr.product_id = mi.product_id where m.status = 'POSTED') x
        join nm.locations l on l.id = x.loc join nm.products p on p.id = x.product_id group by 1) y"""))


def delete(adm, ids, why="Trial"): return call(adm, "void_decide", {"movement_ids": ids, "action": "DELETE", "reason": why})


def db_tests(adm, st, st2, mgr, cas):
    print("── Database rules")
    for en, si in (("Welipenna Branch", "වැලිපැන්න ශාඛාව"), ("Panadura Branch", "පානදුර ශාඛාව")): assert call(adm, "save_branch", {"name_en": en, "name_si": si, "active": True})[0]
    W, P = json.loads(q("select jsonb_agg(code order by id) from nm.locations where kind = 'BRANCH'"))
    ids = json.loads(q("select jsonb_object_agg(barcode, id) from nm.products"))
    call(adm, "bag_save", {"action": "SETUP", "product_id": ids["NM1001"], "qty": 100, "min_qty": 5, "pieces_per_bag": 10}); bags = lambda: int(q("select qty from nm.bags"))
    good = mv(st, "PRODUCTION", [("NM1001", 500), ("NM1002", 200)]); s0, b0 = stock(), bags(); check("Production used bags", b0 == 50, b0)
    # the storekeeper's mistake: 900 instead of 90
    bad = mv(st, "PRODUCTION", [("NM1001", 90)], batches=[{"product_id": ids["NM1001"], "batch_no": "WRONG1", "mfd": "2026-12-30", "exp": "2027-01-02"}]); s1 = stock()
    check("A reason is required", not call(st, "void_ask", {"movement_id": bad, "reason": "  "})[0]); check("Someone else's entry cannot be asked for", not call(st2, "void_ask", {"movement_id": bad, "reason": "x"})[0])
    ok, r = call(st, "void_ask", {"movement_id": bad, "reason": "වැරදි ගණන"}); check("Storekeeper asks to delete", ok and r["void"]["state"] == "PENDING", r); check("Nothing moves until the Admin approves", stock() == s1 and bags() == 41)
    call(st, "void_ask", {"movement_id": bad, "reason": "again"}); check("Asking twice is one request", q("select count(*) from nm.voids") == "1")
    for u, n in ((st, "Storekeeper"), (mgr, "Manager"), (cas, "Cashier")): check(f"{n} cannot delete", not delete(u, [bad])[0] and not call(u, "void_check", {"movement_ids": [bad]})[0])
    ok, b = call(adm, "app_bootstrap"); check("Admin's home shows one request", b["void_waiting"] == 1); ok, b = call(st, "app_bootstrap"); check("Storekeeper sees where the request stands", b["void_waiting"] == 0 and [v["state"] for v in b["voids"]] == ["PENDING"], b["voids"])
    check("Other staff do not see it", call(st2, "app_bootstrap")[1]["voids"] == [] and call(st2, "void_list", ALL)[1]["waiting"] == [])
    ok, l = call(adm, "void_list", ALL); w = l["waiting"][0]; check("Admin sees what would change before deciding", w["void"]["reason"] == "වැරදි ගණන" and [(x["loc"], x["qty"], x["after"]) for x in w["preview"]["places"]] == [("PRODUCTION", -90, 500)] and w["preview"]["bags"][0]["qty"] == 9, w["preview"])
    call(adm, "void_decide", {"movement_ids": [bad], "action": "REJECT", "reason": "count again"}); check("Refused: nothing changes, the note goes back", stock() == s1 and call(st, "app_bootstrap")[1]["voids"][0]["note"] == "count again")
    call(st, "void_ask", {"movement_id": bad, "reason": "වැරදියි"}); call(st, "void_ask", {"movement_id": bad, "withdraw": True}); check("Request can be taken back", call(adm, "app_bootstrap")[1]["void_waiting"] == 0); call(st, "void_ask", {"movement_id": bad, "reason": "වැරදියි"})
    ok, r = delete(adm, [bad], ""); check("Approve: stock and bags are exactly as before the mistake", ok and stock() == s0 and bags() == b0, (r, stock(), bags()))
    ok, r = delete(adm, [bad]); check("Approved twice changes nothing more", ok and r.get("duplicate") and stock() == s0 and bags() == b0, r)
    ok, d = call(st, "daily_production", {}); check("Not on the daily sheet any more", all(e["movement_id"] != bad for e in d["entries"]) and any(e["movement_id"] == good for e in d["entries"]))
    check("Its batch is not offered any more", all(x["batch_no"] != "WRONG1" for x in call(st, "app_bootstrap")[1]["prod_batches"])); v = call(adm, "void_list", ALL)[1]["deleted"][0]; check("The record stays: who asked, who approved, why, what went back", v["void"]["asked_by"] == "Nimal" and v["void"]["by"] == "Owner" and v["void"]["reason"] == "වැරදියි" and v["put_back"] == [{"loc": "PRODUCTION", "product_id": ids["NM1001"], "qty": -90}], v["void"])
    check("Admin deleting directly must write why", not delete(adm, [good], "")[0])
    # bags counted after the entry already include it
    x = mv(st, "PRODUCTION", [("NM1001", 100)]); call(adm, "bag_save", {"action": "COUNT", "product_id": ids["NM1001"], "qty": 33, "request_id": str(uuid.uuid4())}); delete(adm, [x]); check("Bags counted after the entry are left as counted", bags() == 33 and stock() == s0, bags())
    # Mini Store bill, used pieces
    t = mv(st, "TRANSFER", [("NM1001", 300)]); s2 = stock(); ok, r = delete(adm, [good]); check("Production already sent on is refused, with the reason", not ok and "only 200 there" in r and stock() == s2, r)
    c = mv(mgr, "COLLECTION", [("NM1001", 120)], note="shop"); ok, r = delete(adm, [t]); check("A bill whose pieces were collected is refused", not ok and "Mini Store" in r, r); ok, pv = call(adm, "void_check", {"movement_ids": [t]}); check("…and the preview shows it before", any(p["after"] < 0 for p in pv["places"]))
    ok, r = delete(adm, [c, t]); check("Chosen together they go", ok and r["deleted"] == 2 and stock() == s0, r)
    # delivery note: on the way, received with a difference, settled both ways
    for how in (None, "OPEN", "RETURN", "WRITE_OFF"):
        n = "DN2612" + uuid.uuid4().hex[:6].upper(); m = mv(st, "DISPATCH", [("NM1001", 40), ("NM1002", 10)], bill_no=n)
        if how:
            ok, r = call(cas, "post_movement", {"request_id": str(uuid.uuid4()), "type": "RECEIPT", "bill_no": n, "received_by": "Sunethra", "items": [{"barcode": "NM1001", "qty": 36}, {"barcode": "NM1002", "qty": 10}]}); assert ok, r; rid = r["movement"]["id"]
            if how != "OPEN": assert call(adm, "resolve_difference", {"movement_id": m, "action": how})[0]
            check("A receipt cannot be asked for by itself", not call(cas, "void_ask", {"movement_id": rid, "reason": "x"})[0]) if how == "OPEN" else None
        ok, r = delete(adm, [m]); check({None: "Delivery note on the way", "OPEN": "…received with an open difference", "RETURN": "…difference returned", "WRITE_OFF": "…difference written off"}[how] + ": everything goes back", ok and stock() == s0, (r, stock()))
    ok, r = call(adm, "report", ALL); check("No ghost difference or delivery in the report", r["differences"] == [] and r["in_transit"] == []); ok, r = call(cas, "post_movement", {"request_id": str(uuid.uuid4()), "type": "RECEIPT", "bill_no": n, "received_by": "x", "items": []}); check("A deleted bill cannot be received", not ok and "cancelled by the Admin" in r, r)
    # branch: bill, then a return with expired pieces
    b1 = mv(st, "DISPATCH", [("NM1001", 50), ("NM1002", 20)], bill_no="BR261230-AAAA", destination=W, driver="Nuwan"); mv(adm, "RECEIPT", [("NM1001", 50), ("NM1002", 20)], bill_no="BR261230-AAAA", received_by="K"); s3 = stock()
    rt = mv(adm, "DISPATCH", [("NM1001", 5), ("NM1002", 4)], bill_no="RT261230-AAAA", source=W, destination="SHOP", driver="Nuwan", reasons=[{"product_id": ids["NM1001"], "reason": "UNSOLD"}, {"product_id": ids["NM1002"], "reason": "EXPIRED"}]); mv(adm, "RECEIPT", [("NM1001", 5), ("NM1002", 4)], bill_no="RT261230-AAAA", received_by="K")
    check("Expired pieces are in Returns", stock().get("RETURNS:NM1002") == 4, stock()); ok, r = delete(adm, [rt]); check("Deleted return: pieces leave Returns and the shop, back to the branch", ok and stock() == s3, (r, stock()))
    rt = mv(adm, "DISPATCH", [("NM1002", 4)], bill_no="RT261230-BBBB", source=W, destination="SHOP", driver="Nuwan", reasons=[{"product_id": ids["NM1002"], "reason": "DAMAGED"}]); mv(adm, "RECEIPT", [("NM1002", 4)], bill_no="RT261230-BBBB", received_by="K"); call(adm, "write_off_returns", {"items": [{"product_id": ids["NM1002"], "qty": 4}]}); wo = int(q("select max(id) from nm.movements"))
    check("Return already written off is refused alone, goes together with the write-off", not delete(adm, [rt])[0] and delete(adm, [rt, wo])[0] and stock() == s3, stock()); delete(adm, [b1]); check("Branch bill deleted with its receipt", stock() == s0, stock())
    # saved offline, not enough stock: never counted
    ok, r = call(st, "post_movement", {"request_id": str(uuid.uuid4()), "type": "TRANSFER", "items": [{"barcode": "NM1002", "qty": 9000}], "offline": True}); rv = r["movement"]["id"]; call(st, "void_ask", {"movement_id": rv, "reason": "x"}); call(adm, "resolve_review", {"movement_id": rv, "action": "CANCEL"}); delete(adm, [rv], ""); check("Entry in review: no stock change and no request left hanging", stock() == s0 and call(adm, "app_bootstrap")[1]["void_waiting"] == 0)
    # the phone sends a deleted entry again (lost reply)
    rid = str(uuid.uuid4()); e = {"request_id": rid, "type": "PRODUCTION", "items": [{"barcode": "NM1003", "qty": 7}]}; m = call(st, "post_movement", e)[1]["movement"]["id"]; delete(adm, [m]); ok, r = call(st, "post_movement", e); check("A phone sending it again does not bring it back", ok and r["status"] == "CANCELLED" and stock() == s0, r["status"])
    # receipt and delete at the same moment
    odd = []
    for i in range(12):
        n = f"DN261230-R{i:03d}"; m = mv(st, "DISPATCH", [("NM1001", 10)], bill_no=n); out = {}
        a = threading.Thread(target=lambda: out.update(a=delete(adm, [m]))); b = threading.Thread(target=lambda: out.update(b=call(cas, "post_movement", {"request_id": str(uuid.uuid4()), "type": "RECEIPT", "bill_no": n, "received_by": "K", "items": [{"barcode": "NM1001", "qty": 10}]})))
        for x in random.sample([a, b], 2): x.start()
        a.join(); b.join()
        if not out["a"][0] or stock() != s0: odd.append((out, stock()))
    check("Receiving and deleting at the same moment always ends right", not odd, odd[:1])
    # random work, then delete everything in a random order that the rules allow
    rnd = random.Random(7); roots = [good]
    for i in range(60):
        typ = rnd.choice(["P", "P", "T", "C", "D", "D"]); bc = rnd.choice(["NM1001", "NM1002", "NM1003"]); n = rnd.randint(1, 60)
        try:
            if typ == "P": roots.append(mv(st, "PRODUCTION", [(bc, n * 3)]))
            if typ == "T": roots.append(mv(st, "TRANSFER", [(bc, n)]))
            if typ == "C": roots.append(mv(mgr, "COLLECTION", [(bc, n)], note="n"))
            if typ == "D":
                no = f"DN261231-Z{i:03d}"; roots.append(mv(st, "DISPATCH", [(bc, n)], bill_no=no))
                if rnd.random() < .7: mv(cas, "RECEIPT", [(bc, rnd.randint(0, n))], bill_no=no, received_by="K")
        except (AssertionError, KeyError): pass
    check("Stock equals the entries before deleting", stock() == ledger(), (stock(), ledger())); wrong, left, rounds = 0, roots[:], 0
    while left and rounds < 40:
        rnd.shuffle(left); rounds += 1
        for m in left[:]:
            if delete(adm, [m])[0]: left.remove(m)
            wrong += stock() != ledger()
    check(f"{len(roots)} random entries deleted one by one: always equal, ends at zero", not wrong and not left and stock() == {}, (wrong, len(left), stock()))
    rep = call(adm, "report", ALL)[1]; check("Report agrees: nothing left anywhere", all(v == 0 for p in rep["products"] for v in p["balance_end"].values()))
    check("Not open without a sign-in; the record table is closed", all(q(f"select has_function_privilege('anon','public.{f}(jsonb)','execute')") == "f" for f in ("void_list", "void_ask", "void_check", "void_decide")) and q("select has_table_privilege('authenticated','nm.voids','select')") == "f" and q("select has_function_privilege('authenticated','nm.void_family(bigint[])','execute')") == "f")
    check("Bad input is refused", not delete(adm, [])[0] and not delete(adm, ["1; drop"])[0] and not delete(adm, [999999])[0] and not call(adm, "void_decide", {"movement_ids": [good], "action": "X"})[0])
    ok, r = call(adm, "admin_master_reset", {"confirm": "RESET"}); check("Master reset still works", ok and q("select count(*) from nm.voids") == "0", r if not ok else "")


async def ui_tests(adm, st):
    print("── Phones (headless Chrome)")
    srv, _ = M.serve(DB, PORT); errs = []; os.makedirs(f"{HERE}/screens", exist_ok=True); shot = lambda pg, n: pg.screenshot(path=f"{HERE}/screens/{n}.png", full_page=True)
    async with async_playwright() as p:
        b = await p.chromium.launch(executable_path="/usr/bin/google-chrome")

        async def phone(user):
            ctx = await b.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=2, is_mobile=True); pg = await ctx.new_page(); pg.on("pageerror", lambda e: errs.append(str(e)))
            await pg.goto(BASE); await pg.fill("input[name=u]", user); await pg.fill("input[name=p]", "pw123456"); await pg.click("#f button"); await pg.wait_for_selector("text=Hello"); return ctx, pg

        sctx, sp = await phone("stores"); post = lambda typ, items, **k: sp.evaluate("async a => { const e = {rid: crypto.randomUUID(), type: a.typ, items: a.items.map(([bc, qty]) => { const p = productByBarcode(bc); return {product_id: p.id, name_en: p.name_en, name_si: p.name_si, qty, ...(a.typ === 'TRANSFER' ? {batch_no: 'T1', mfd: todayLk(), exp: '2027-06-30', rack_size: 50} : {})}; }), note: '', status: 'pending', user_id: session().user_id, user_name: me().full_name, saved_at: new Date().toISOString(), saved_lk: lkTime(Date.now()), ...a.k}; S.queue.unshift(e); saveQueue(); await syncAll(); return S.queue[0].movement.id; }", {"typ": typ, "items": items, "k": k})
        await post("PRODUCTION", [["NM1001", 500]]); tr = await post("TRANSFER", [["NM1001", 300]], bill_no="MS261230-TRYA"); s1 = stock()
        await sp.evaluate("location.hash = 'entries'"); await sp.wait_for_selector("text=MS261230-TRYA"); await shot(sp, "70_entries"); await sp.locator(".entry", has_text="MS261230-TRYA").locator("text=Ask to delete").click()
        await sp.wait_for_selector("[data-why]"); await sp.click("[data-send]"); await sp.wait_for_timeout(300); check("Reason is asked for", q("select count(*) from nm.voids") == "0"); await sp.fill("[data-why]", "300 නෙවෙයි 30"); await shot(sp, "71_ask"); await sp.click("[data-send]"); await sp.wait_for_selector("#vWait >> text=Waiting for the Admin")
        check("Storekeeper's request is waiting, stock unchanged", stock() == s1 and await sp.locator("#vWait [data-ok]").count() == 0); await shot(sp, "72_waiting"); await sp.evaluate("location.hash = 'entries'"); await sp.wait_for_selector("text=Waiting for the Admin"); check("My entries shows it is waiting", True)
        actx, ap = await phone("owner"); await ap.wait_for_selector("text=1 delete request waiting"); await shot(ap, "73_admin_home"); await ap.click("text=1 delete request waiting"); await ap.wait_for_selector("[data-ok]"); t = await ap.inner_text("#vWait"); check("Admin sees the bill, the reason and the stock after", "MS261230-TRYA" in t and "300 නෙවෙයි 30" in t and "+300" in t and "−300" in t, t); await shot(ap, "74_approve")
        await ap.click("[data-ok]"); await ap.wait_for_timeout(300); check("One tap is not enough", stock() == s1); await ap.click("[data-ok]"); await ap.wait_for_selector("#vDone >> text=MS261230-TRYA"); check("Approved: stock is back in the Production Store", stock() == {"PRODUCTION:NM1001": 500}, stock()); await shot(ap, "75_deleted")
        await sp.evaluate("syncAll()"); await sp.wait_for_selector("text=stock went back"); check("Storekeeper sees it is deleted, by whom", "Owner" in await sp.locator(".entry", has_text="MS261230-TRYA").inner_text())
        # trial bills: several together
        await post("TRANSFER", [["NM1001", 200]], bill_no="MS261230-TRYB"); await post("DISPATCH", [["NM1001", 100]], bill_no="DN261230-TRYC", destination="SHOP", source="PRODUCTION"); s2 = stock()
        await ap.evaluate("location.hash = 'home'"); await ap.wait_for_selector("text=Delete a wrong bill"); await ap.click("text=Delete a wrong bill"); await ap.wait_for_selector("[data-pick]"); check("Admin can choose any entry", await ap.locator("[data-pick]").count() == 3)
        await ap.locator("label.entry", has_text="Production intake").locator("input").check(); await ap.wait_for_selector("#vCheck >> text=Cannot delete yet"); check("Production already sent: blocked, and says what to do", await ap.locator("#vDel").count() == 0); await shot(ap, "76_blocked")
        await ap.locator("label.entry", has_text="TRYB").locator("input").check(); await ap.locator("label.entry", has_text="TRYC").locator("input").check(); await ap.wait_for_selector("#vDel"); await ap.click("#vDel"); await ap.click("#vDel"); await ap.wait_for_timeout(500); check("Reason is required", stock() == s2 and await ap.locator("#vDel").is_enabled())
        await ap.fill("#vWhy", "Trial"); await shot(ap, "77_together"); await ap.click("#vDel"); await ap.click("#vDel"); await ap.wait_for_selector("#vDone >> text=TRYC"); check("All trial entries deleted together, stock zero", stock() == {}, stock())
        # from the bills dashboard
        await post("PRODUCTION", [["NM1002", 50]]); m = await post("TRANSFER", [["NM1002", 20]], bill_no="MS261230-TRYD"); await ap.evaluate("location.hash = 'admin-bills'"); await ap.click(f"[data-bill='{m}']"); await ap.click("text=Delete this bill"); await ap.wait_for_selector("#vDel"); check("Bill opened from the dashboard is already chosen", await ap.locator("[data-pick]:checked").count() == 1)
        await ap.fill("#vWhy", "wrong"); await actx.set_offline(True); await ap.click("#vDel"); await ap.click("#vDel"); await ap.wait_for_timeout(800); check("No internet: nothing changes and it can be tried again", stock().get("MINI:NM1002") == 20 and await ap.locator("#vDel").is_enabled()); await actx.set_offline(False); await ap.click("#vDel"); await ap.click("#vDel"); await ap.wait_for_selector("#vDone >> text=TRYD"); check("Back online: deleted", stock() == {"PRODUCTION:NM1002": 50}, stock())
        await ap.evaluate("location.hash = 'admin-bills'"); await ap.wait_for_selector("text=TRYD"); check("Dashboard shows the deleted bill as cancelled", "Cancelled" in await ap.locator("tr", has_text="TRYD").inner_text())
        check("Fits the phone width", await ap.evaluate("document.documentElement.scrollWidth <= innerWidth + 1") and await sp.evaluate("document.documentElement.scrollWidth <= innerWidth + 1")); check("No JavaScript errors", not errs, errs[:3]); await b.close()


if __name__ == "__main__":
    fresh_db(); adm = signup("owner", "Owner"); us = [signup(*x) for x in (("stores", "Nimal"), ("stores2", "Sunil"), ("mgr", "Kamal"), ("cash", "Rani"))]
    for u, r in zip(us, ("STOREKEEPER", "STOREKEEPER", "MANAGER", "CASHIER")): ok, x = call(adm, "admin_update_staff", {"user_id": u, "role": r}); assert ok, x
    db_tests(adm, *us); asyncio.run(ui_tests(adm, us[0]))
    print(f"\nDelete tests: {len(PASS)} passed, {len(FAIL)} failed"); sys.exit(1 if FAIL else 0)
