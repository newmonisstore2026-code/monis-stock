# New Monis Stock – change log

Live app: https://newmonisstore2026-code.github.io/monis-stock/
Database: Supabase project `new-monis` (hmlrniqcccrjemltrkgy). All times Asia/Colombo.

| Version | Date (LK) | What changed | Database script |
|---|---|---|---|
| v2.19.0 | 2026-12-30 | Delete a wrong bill or entry: staff ask to delete their own entry with a reason, the Admin sees the stock before and after and approves or refuses; the Admin can also delete one or several entries directly (trial bills). Stock goes back to where it was in one step, a received bill goes with its receipt and settled difference, bags used go back unless counted later. Refused when later bills already used the pieces. Deleted entries leave every report and total; who asked, who approved, when, why and what went back stay on record | update_18_delete_entries.sql |
| v2.18.0 | 2026-12-30 | Daily production report on the home screen (Storekeeper, Admin): one A4 sheet per day to print and file – item, batch, MFD, EXP, quantity, packets, produced by, entered by, plus the stock in every place and three signatures. Any earlier day can be printed; offline shows the last copy saved on the phone with a warning. Production intake now asks for packets (0 if not packed) and who produced the item | update_17_daily_production.sql |
| v2.17.0 | 2026-12-30 | Storekeeper: "Stock report (view / print)" on the home screen – choose dates, see totals, balances and movements, Print / Save as PDF. View only: differences and "needs review" entries are still settled by the Admin only; Manager and Cashier have no report. Printed report: no buttons on the paper, headings stay with their table | update_16_storekeeper_report.sql |
| v2.16.0 | 2026-12-26 | Bag Stock: Admin can reset the bag stock (type RESET). All bag counts go to 0 and bag history is cleared; bag types, minimum levels and production stock stay | update_15_bag_reset.sql |
| v2.15.0 | 2026-12-26 | Bag Stock screen (Storekeeper, Admin): bags per item, minimum level, pieces per bag, add bags, correct count, history. Production intake takes the bags off automatically, once per entry. At the minimum level: red "Bag stock low" card on the home screen and a Telegram message to the owner (edge function bag-stock-telegram, retried until delivered). Master reset keeps bag stock | update_14_bag_stock.sql |
| v2.14.0 | 2026-12-21 | Send to Branch: from the Production Store choose a production batch for each item (batch no, MFD, EXP on the bill); "Per token" quantity per item; branch delivery bills (BR…) print item tokens under the bill: 2.5 in × 2.5 in, 2 columns, 1 cm gap, 8 per A4 (item, quantity, batch, MFD→EXP, bill no, date & time, from → to, sent by, token k of n, bill barcode) | update_13_branch_batches.sql |
| v2.13.0 | 2026-12-21 | Admin → Staff: 🗑 Delete sign-in (tap twice to confirm). Cannot delete yourself; staff with stock entries are kept (use Switch off). Sign-ups from other New Monis apps (Snacks, Display) no longer appear in the Stock staff list | update_12_delete_staff.sql |
| v2.12.1 | 2026-12-21 | App renamed "New Monis Production Stocks" (title, home-screen name "NM Production", header); new icon with cookies | none |
| v2.12.0 | 2026-12-13 | Main Shop delivery notes include A4 item tokens (2 × 2 in, 3 × 4, 1 cm gaps). Scan the bill, then scan a token to select its item and enter the actual count. | none |
| v2.11.1 | 2026-12-13 | Keep phone preview scaling out of A4 barcode label printing and PDF output | none |
| v2.11.0 | 2026-12-12 | Barcode label sheets: 3 in × 1.4 in labels, 2 columns, 1 cm gap, 14 per A4 (bigger barcode and names) | none |
| v2.10.0 | 2026-12-12 | Add new item: Admin taps ✏ Edit on any item to change Sinhala / English name and barcode (scan, type or "Make a new barcode" = next NM code), see the label and print it; screen shows the next automatic barcode for items without one | none |
| v2.9.0 | 2026-12-12 | Admin → Reset tab: master reset for trial data (type RESET). Clears every stock entry, bill and balance; keeps items, places, staff, presets, rack sizes; each reset logged; entries saved on phones before the reset are not counted and are cleared from phones | update_10_master_reset.sql |
| v2.8.0 | 2026-12-12 | Staff linked to a place (Admin → Staff → "Works at"); branch Manager makes Welipenna ↔ Panadura transfer bills (TR…) and returns to the Main Shop (RT…) with a reason per item (Unsold / Expired / Damaged); receiving place scans to confirm and only staff of that place can confirm; Expired / Damaged returns go to "Returns" until the Admin writes them off (Bills dashboard); home warns about production batches expiring within 2 days | update_9_transfers_returns.sql |
| v2.7.0 | 2026-12-12 | Production intake records batch no, MFD, EXP and quantity per item (Storekeeper / Admin); "Choose the item" list beside the scanner; Send to Mini Store suggests the day's production batches and fills in the dates; Shop renamed "Main Shop / ප්‍රධාන සාප්පුව"; items Wine Drops, Nanakatha Small/Large, Butter Cake, Fruit Cake added (NM1004–NM1008) | update_8_production_batches.sql |
| v2.6.0 | 2026-12-12 | Admin (owner) can do every job for testing and cover: production intake, Mini Store bill + rack tokens, branch bills from Production Store / Mini Store / Shop, Shop delivery, collection, receiving; Admin creates staff sign-ins (name, username, password, role) in one step under Staff | update_7_admin_does_all.sql |
| v2.5.0 | 2026-12-12 | A bill with a barcode for every send: Production Store → Mini Store bill (MS…) with batch no, MFD, EXP and rack size per item, printed with 2 × 2 in rack tokens (3 columns, 1 cm gap, 12 per A4; one token per rack, adding up to the bill); Storekeeper sends Mini Store → Branch and Manager sends Shop → Branch (branch bill BR…, branch scans to confirm); "return missing" goes back to where it was sent from; Bills dashboard shows From → To and Mini Store bills; app version shown on home screen. Branches Welipenna (BR10) and Panadura (BR11) added | update_6_all_bills.sql |
| v2.4.0 | 2026-12-01 | Branches + presets (item lists); Storekeeper sends Production Store → Branch with an auto-numbered bill (BR…), barcode, driver, vehicle, signed-in person; Manager/Cashier scans and confirms; Admin bills dashboard (tap a bill to see items, who confirmed, user ID, time; print/PDF); branch balance columns | update_5_branches.sql |
| v2.3.0 | 2026-12-01 | A4 barcode label sheets: 2.5 in × 1 in labels, 2 columns, 1 cm gap, 18 per page, print / Save as PDF (Storekeeper, Admin) | none |
| v2.2.0 | 2026-12-01 | Production Store → Shop direct with delivery note (DN…), Shop confirms by scanning, differences to Admin (return / write off), Cashier role, automatic app update on phones | update_3_direct_to_shop.sql |
| v2.1.0 | 2026-12-01 | Storekeeper can add new items (Sinhala/English names, scan or auto barcode, label) | update_2_add_items.sql |
| v2.0.0 | 2026-12-01 | PWA on GitHub Pages + Supabase: sign-ins, roles, production intake, Mini Store transfer, Shop collection, offline saving and sync without duplicates, Admin report | supabase_setup.sql |

`supabase_setup.sql` already contains every update: a brand-new database needs only that file.

## How to make a new update
1. Tell Claude what to change (in the "Bakery stock app PWA" chat, or a new chat with the project summary).
2. Claude builds and tests it, then asks for **OK**.
3. Claude runs the database change in Supabase and uploads the app files here; phones update themselves.
4. Add a row to this table.

`project/test/` holds the automated tests (Postgres 16 + headless Chrome) used before each release.
