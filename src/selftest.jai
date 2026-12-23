// `uppies.exe -selftest`: runs the sample API through the real parser and
// store, and checks the formatting and parsing helpers. Exit code 0 = pass.

selftest :: () -> int {
    demo_init();
    failures := 0;
    check :: (ok: bool, what: string) #expand {
        if !ok { print("FAIL: %\n", what); `failures += 1; }
        else print("ok:   %\n", what);
    }
    ORIGIN :: "https://api.up.com.au";

    r := demo_execute("GET", "/api/v1/accounts?page%5Bsize%5D=100", "");
    doc, ok := json_parse(r.body);
    check(ok && r.status == 200, "accounts parse");
    accounts: [..] Account;
    for * json_array(json_get(*doc, "data")) array_add(*accounts, parse_account(it));
    store_merge_accounts(*store, accounts);
    check(store.accounts.count == 7, tprint("7 accounts (got %)", store.accounts.count));
    for store.accounts print("      % % % %\n", it.name, it.type, it.ownership, format_money(it.balance));

    r = demo_execute("GET", "/api/v1/categories", "");
    doc, ok = json_parse(r.body);
    categories: [..] Category;
    for * json_array(json_get(*doc, "data")) array_add(*categories, parse_category(it));
    store_merge_categories(*store, categories);
    check(store.categories.count > 40, tprint("categories (got %)", store.categories.count));

    path := "/api/v1/transactions?page%5Bsize%5D=100";
    pages := 0;
    start := seconds_since_init();
    while path.count {
        r = demo_execute("GET", path, "");
        doc, ok = json_parse(r.body);
        if !ok { print("parse error: %\n", slice(r.body, 0, min(r.body.count, 400))); break; }
        batch: [..] Transaction;
        for * json_array(json_get(*doc, "data")) array_add(*batch, parse_transaction(it, *store));
        store_merge_transactions(*store, batch, 0);
        next := json_string(json_at(*doc, "links", "next"));
        path = ifx next.count then copy_string(slice(next, ORIGIN.count, next.count - ORIGIN.count)) else "";
        pages += 1;
    }
    print("      % pages, % transactions in % s (incl. simulated latency)\n", pages, store.transactions.count, formatFloat(seconds_since_init() - start, trailing_width = 2));
    check(store.transactions.count > 2000, "transactions loaded");

    sorted := true;
    for 1..store.transactions.count - 1 if store.transactions[it].created.utc > store.transactions[it - 1].created.utc sorted = false;
    check(sorted, "newest first");
    held := 0;
    for store.transactions if it.status == .HELD held += 1;
    check(held > 0, tprint("held transactions present (%)", held));

    // Each account's balance minus everything in its history is the balance
    // it had before the history starts; it must not be negative (but for a
    // loan, which starts at what was borrowed).
    for a, ai: store.accounts {
        sum: s64;
        for store.transactions if it.account == ai sum += balance_effect(*it);
        print("      % balance % = opening % + history %\n", a.name, format_money(a.balance), format_money(a.balance - sum), format_money(sum));
        if a.type == .HOME_LOAN check(a.balance - sum < 0, tprint("% opening balance is what was borrowed", a.name));
        else check(a.balance - sum >= 0, tprint("% opening balance not negative", a.name));
    }

    t := *store.transactions[0];
    print("      newest: % | % | % | % | %\n", format_timestamp_full(t.created), t.description, format_money(t.amount), category_name(*store, t.category), t.status);
    check(store_find_transaction(*store, t.id) == 0, "lookup by id");

    takeaway := store_find_category(*store, "takeaway");
    check(takeaway >= 0, "category lookup");
    r = demo_execute("PATCH", tprint("/api/v1/transactions/%/relationships/category", t.id), "{\"data\":{\"type\":\"categories\",\"id\":\"takeaway\"}}");
    check(r.status == 204 || r.status == 403, tprint("categorise (status %)", r.status));
    r = demo_execute("PATCH", tprint("/api/v1/transactions/%/relationships/category", t.id), "{\"data\":{\"type\":\"categories\",\"id\":\"good-life\"}}");
    check(r.status == 422 || r.status == 403, tprint("parent category rejected (status %)", r.status));
    print("      error document: %\n", parse_api_error(r.body));

    r = demo_execute("GET", "/api/v1/webhooks", "");
    doc, ok = json_parse(r.body);
    hooks := json_array(json_get(*doc, "data"));
    check(hooks.count == 2, "webhooks listed");
    if hooks.count == 2 {
        w := parse_webhook(*hooks[1]);
        r = demo_execute("GET", tprint("/api/v1/webhooks/%/logs?%", w.id, query_param("page[size]", "30")), "");
        doc, ok = json_parse(r.body);
        logs := json_array(json_get(*doc, "data"));
        check(logs.count == 30, tprint("webhook logs page (got %)", logs.count));
        if logs.count {
            l := parse_webhook_log(*logs[0]);
            print("      log: % % % %\n", l.event_type, l.delivery, l.status_code, format_timestamp_full(l.created));
        }
    }

    // Recurring payments in the sample history: monthly subscriptions (one
    // with a price rise, two from one merchant, one on the 31st, one
    // cancelled), a yearly renewal, a fortnightly debit, quarterly bills that
    // vary, rent, insurance, pay with a rise, a partner's weekly share; and
    // none of the everyday shopping, eating out or paying friends back.
    lt := platform_local_time();
    today := floor_div(lt.utc_seconds + lt.offset_minutes * 60, SECONDS_PER_DAY);
    rec: Recurring_State;
    started := seconds_since_init();
    recurring_compute(*rec, *store, today);
    print("      % recurring series from % transactions in % ms\n", rec.series.count, store.transactions.count, formatFloat((seconds_since_init() - started) * 1000, trailing_width = 2));
    for rec.series print("      recurring: % · % % · % · next % · %%\n", it.name, CADENCE_LABELS[it.cadence], RECURRING_KIND_LABELS[it.kind], format_money(it.amount),
                         format_date(it.next_day), ifx it.active then "active" else "ended", ifx it.variable then " · varies" else "");
    netflix := find_series(*rec, "Netflix");
    check(netflix && netflix.cadence == .MONTHLY && netflix.kind == .SUBSCRIPTION && netflix.active && !netflix.variable
          && civil_from_days(netflix.next_day).day == 8 && netflix.next_day >= today - 1 && netflix.next_day <= today + 31, "recurring: Netflix monthly, next on the 8th");
    check(netflix && netflix.amount == -2299 && netflix.previous_amount == 1899 && recurring_recent_change(netflix, today), "recurring: Netflix's rise past the price groups joins them, and is recent");
    if netflix check(rec.of_txn[rec.members[netflix.first + netflix.count - 1]] == netflix - rec.series.data, "recurring: a transaction knows its series");
    spotify := find_series(*rec, "Spotify");
    check(spotify && spotify.cadence == .MONTHLY && spotify.amount == -1499 && spotify.previous_amount == 1399, "recurring: Spotify's price rise continues it");
    icloud := find_series(*rec, "Apple", 449);
    music := find_series(*rec, "Apple", 1299);
    check(icloud && music && icloud.cadence == .MONTHLY && music.cadence == .MONTHLY && icloud.id != music.id, "recurring: two subscriptions from Apple");
    canva := find_series(*rec, "Canva");
    if canva {
        month := month_key_from_day(canva.next_day);
        check(canva.cadence == .MONTHLY && canva.active && civil_from_days(canva.next_day).day == min(31, days_in_month(month)), tprint("recurring: on the 31st, or the month's last day (next %)", format_date(canva.next_day)));
    } else check(false, "recurring: Canva found");
    stan := find_series(*rec, "Stan");
    check(stan && !stan.active, "recurring: Stan was cancelled");
    prime := find_series(*rec, "Amazon Prime");
    check(prime && prime.cadence == .YEARLY && prime.active && prime.amount == -7900, "recurring: Amazon Prime renews yearly");
    gym := find_series(*rec, "Anytime Fitness");
    check(gym && gym.cadence == .FORTNIGHTLY && gym.kind == .SUBSCRIPTION && gym.active, "recurring: the gym, fortnightly");
    pay := find_series(*rec, "ACME Logistics");
    check(pay && pay.kind == .INCOME && pay.cadence == .FORTNIGHTLY && pay.amount == 341280 && pay.previous_amount == 328450, "recurring: pay, fortnightly, with a rise");
    agl := find_series(*rec, "AGL");
    water := find_series(*rec, "Yarra Valley Water");
    check(agl && water && agl.cadence == .QUARTERLY && water.cadence == .QUARTERLY && agl.kind == .BILL && agl.variable && water.variable, "recurring: quarterly bills that vary");
    rent := find_series(*rec, "Ray White Richmond");
    check(rent && rent.kind == .BILL && rent.cadence == .MONTHLY && rent.amount == -235000, "recurring: rent");
    bupa := find_series(*rec, "Bupa");
    check(bupa && bupa.kind == .BILL && bupa.cadence == .MONTHLY, "recurring: health insurance is a bill");
    share := find_series(*rec, "Alex Morgan");
    check(share && share.kind == .INCOME && share.cadence == .WEEKLY, "recurring: a partner's weekly share into 2Up");
    stray: [..] string;
    stray.allocator = temp;
    for string.["Woolworths", "Coles", "Seven Seeds", "Uber Eats", "Uber", "DiDi", "Domino's", "The Iconic", "Steam", "Ticketek",
                "Interest", "Round Up", "Cashback", "Priya Nair", "Ben Okafor", "Mia Rossi", "Tom Nguyen"] {
        if find_series(*rec, it) array_add(*stray, it);
    }
    check(!stray.count, tprint("recurring: nothing found in everyday spending (found: %)", stray));
    check(rec.subscriptions_monthly > 0 && rec.bills_monthly > 0 && rec.income_monthly > 0, tprint("recurring: monthly totals (subscriptions %, bills %, income %)",
          format_money(rec.subscriptions_monthly), format_money(rec.bills_monthly), format_money(rec.income_monthly)));

    // The home loan left out of totals: its balance and its interest leave
    // them, and the repayments into it become money out. On its own it is
    // still shown in full.
    {
        loan, spending := -1, -1;
        for store.accounts {
            if it.type == .HOME_LOAN loan = it_index;
            if it.name == "Spending" spending = it_index;
        }
        check(loan >= 0 && spending >= 0, "excluded: the sample has a home loan");
        if loan >= 0 && spending >= 0 {
            settings.exclude_transfers = true;
            p := Period.{today - 89, today};
            repaid, interest: s64;
            for * store.transactions {
                if it.day < p.first || it.day > p.last continue;
                if it.account == spending && it.transfer_account == loan repaid -= it.amount;
                if it.account == loan && !is_transfer(it) && it.amount < 0 interest -= it.amount;
            }
            check(repaid > 0 && interest > 0, tprint("excluded: repayments (%) and interest (%) in 90 days", format_money(repaid), format_money(interest)));

            analytics_update(today);
            total := total_balance_at(today);
            flow := period_flow(p);
            alone := period_flow(p, loan);
            month := month_key_from_day(today) - analytics.first_month;
            month_out := analytics.month_out[month];
            month_flow := period_flow(.{first_day_of_month(month_key_from_day(today)), today});

            array_add(*user_data.excluded_ids, copy_string(store.accounts[loan].id));
            user_data.excluded_version += 1;
            analytics_update(today);
            check(account_excluded(loan) && !account_excluded(spending) && excluded_count == 1, "excluded: only the loan");
            check(total_balance_at(today) == total - store.accounts[loan].balance, "excluded: its balance leaves the total");
            after := period_flow(p);
            check(after.money_out == flow.money_out - interest + repaid && after.money_in == flow.money_in,
                  tprint("excluded: money out % → % (less interest, plus repayments)", format_money(flow.money_out), format_money(after.money_out)));
            month_after := period_flow(.{first_day_of_month(month_key_from_day(today)), today});
            check(analytics.month_out[month] - month_out == month_after.money_out - month_flow.money_out, "excluded: this month's money out agrees with the period's");
            alone_after := period_flow(p, loan);
            check(alone_after.money_out == alone.money_out && alone_after.money_in == alone.money_in, "excluded: on its own it is shown in full");
            excluded_rec: Recurring_State;
            recurring_compute(*excluded_rec, *store, today);
            repayment := find_series(*excluded_rec, "Transfer to Home Loan");
            check(!find_series(*rec, "Transfer to Home Loan") && repayment && repayment.kind == .BILL && repayment.cadence == .MONTHLY && repayment.active,
                  "excluded: repayments into it are a monthly bill");

            recurring.hidden.count = 0;
            array_add(*recurring.hidden, 0xC0FFEE);
            text := user_data_text();
            user_data_parse(tprint("%\nsomething-newer 1\n", text));
            check(recurring.hidden.count == 1 && recurring.hidden[0] == 0xC0FFEE && user_data.excluded_ids.count == 1 && user_data.excluded_ids[0] == store.accounts[loan].id,
                  "user.bin: hidden series and excluded accounts read back, newer lines skipped");
            user_data_parse("");
            analytics_update(today);
            check(!excluded_count && total_balance_at(today) == total, "excluded: counted again");
        }
    }

    // Edge cases, on a made-up history.
    {
        made_up: Store;
        array_add(*made_up.accounts, .{id = "account", name = "Spending", type = .TRANSACTIONAL});
        on :: (s: *Store, name: string, year: int, month: int, day: int, cents: s64, method := Card_Method.CARD_ON_FILE) {
            t := array_add(*s.transactions);
            t.id = name;
            t.description = name;
            t.amount = -cents;
            t.day = cast(s32) days_from_civil(year, month, day);
            t.month = month_key_from_day(t.day);
            t.account = 0;
            t.categorizable = true;
            t.card_method = method;
            t.transaction_type = "Purchase";
        }
        for string.["Jan 31", "Feb 28", "Mar 31", "Apr 30", "May 31"] on(*made_up, "Month End", 2025, it_index + 1, ifx it_index == 1 then 28 else ifx it_index == 3 then 30 else 31, 999);
        for int.[1, 2, 4, 5, 6] on(*made_up, "Skipped", 2025, it, 5, 1500);
        on(*made_up, "Renewal", 2023, 7, 1, 9900);
        on(*made_up, "Renewal", 2024, 7, 2, 9900);
        on(*made_up, "Yearly Shop", 2023, 8, 1, 4500, .ECOMMERCE);
        on(*made_up, "Yearly Shop", 2024, 8, 1, 4500, .ECOMMERCE);
        for int.[11, 12] on(*made_up, "Cancelled", 2024, it, 15, 800);
        for int.[1, 2] on(*made_up, "Cancelled", 2025, it, 15, 800);
        every :: (s: *Store, name: string, year: int, month: int, day: int, days: int, count: int, cents: s64, method := Card_Method.CARD_ON_FILE) {
            for 0..count - 1 {
                c := civil_from_days(days_from_civil(year, month, day) + it * days);
                on(s, name, c.year, c.month, c.day, cents, method);
            }
        }
        every(*made_up, "Cafe", 2025, 4, 28, 7, 6, 450, .CONTACTLESS);
        every(*made_up, "Weekly", 2025, 4, 21, 7, 6, 1000, .ECOMMERCE);
        every(*made_up, "Four Weekly", 2025, 2, 3, 28, 5, 2000);
        on(*made_up, "Random", 2025, 2, 1, 3000, .ECOMMERCE);
        on(*made_up, "Random", 2025, 2, 10, 3000, .ECOMMERCE);
        on(*made_up, "Random", 2025, 3, 22, 3000, .ECOMMERCE);
        quick_sort(made_up.transactions, (a: Transaction, b: Transaction) -> int { return b.day - a.day; });
        made_up_today := days_from_civil(2025, 6, 10);
        out: Recurring_State;
        recurring_compute(*out, *made_up, made_up_today);
        for out.series print("      made up: % · % · next % · % missed · %\n", it.name, CADENCE_LABELS[it.cadence], format_date(it.next_day), it.missed, ifx it.active then "active" else "ended");
        month_end := find_series(*out, "Month End");
        check(month_end && month_end.cadence == .MONTHLY && month_end.next_day == days_from_civil(2025, 6, 30), "recurring: month-end charges, next on 30 Jun");
        skipped := find_series(*out, "Skipped");
        check(skipped && skipped.cadence == .MONTHLY && skipped.missed == 1 && skipped.active, "recurring: one missed month is still monthly");
        renewal := find_series(*out, "Renewal");
        check(renewal && renewal.cadence == .YEARLY && renewal.active && renewal.next_day == days_from_civil(2025, 7, 2), "recurring: a yearly renewal from two charges on file");
        check(!find_series(*out, "Yearly Shop"), "recurring: two online purchases a year apart aren't a renewal");
        cancelled := find_series(*out, "Cancelled");
        check(cancelled && !cancelled.active, "recurring: stopped months ago");
        check(!find_series(*out, "Cafe"), "recurring: bought in person is never a subscription");
        weekly := find_series(*out, "Weekly");
        check(weekly && weekly.cadence == .WEEKLY, "recurring: weekly");
        four := find_series(*out, "Four Weekly");
        check(four && four.cadence == .FOUR_WEEKLY, "recurring: every four weeks, not monthly");
        check(!find_series(*out, "Random"), "recurring: three purchases at odd gaps aren't a series");

        // The 31st, seen last from two shorter months; and the 30th, which stays the 30th.
        ends: Store;
        array_add(*ends.accounts, .{id = "account", name = "Spending", type = .TRANSACTIONAL});
        for int.[30, 31, 30] on(*ends, "On The 31st", 2026, 9 + it_index, it, 999);
        for int.[30, 30, 30] on(*ends, "On The 30th", 2026, 9 + it_index, it, 5000);
        quick_sort(ends.transactions, (a: Transaction, b: Transaction) -> int { return b.day - a.day; });
        ends_out: Recurring_State;
        recurring_compute(*ends_out, *ends, days_from_civil(2026, 12, 10));
        on_31st := find_series(*ends_out, "On The 31st");
        on_30th := find_series(*ends_out, "On The 30th");
        check(on_31st && on_31st.next_day == days_from_civil(2026, 12, 31), "recurring: 30 Sep, 31 Oct, 30 Nov: next on 31 Dec");
        check(on_30th && on_30th.next_day == days_from_civil(2026, 12, 30), "recurring: 30 Sep, 30 Oct, 30 Nov: next on 30 Dec");
    }

    // Undo: a step's edits still in place are reversed, newest first; one put
    // back since (its write failed) is left alone. A write on its own is a
    // step of its own.
    {
        groceries := store_find_category(*store, "groceries");
        picks: [..] s32;
        picks.allocator = temp;
        for store.transactions {
            if picks.count == 2 break;
            if it.categorizable && it.category >= 0 && it.category != groceries && it.tag_count < MAX_TAGS array_add(*picks, cast(s32) it_index);
        }
        if picks.count == 2 {
            first, second := picks[0], picks[1];
            original_first, original_second := store.transactions[first].category, store.transactions[second].category;
            undo_clear();
            undo_begin();
            for picks {
                t := *store.transactions[it];
                before := store.categories[t.category].id;
                store_set_category(*store, it, groceries);
                undo_note(.CATEGORY, t.id, before, "groceries");
            }
            tag := store_intern_tag(*store, "Undo test");
            store_add_tag(*store, first, tag);
            undo_note(.ADD_TAG, store.transactions[first].id, "", "Undo test");
            step := undo_end("2 transactions categorised as Groceries.");
            check(step != 0 && step == undo_latest(), "undo: a batch of writes is one step");
            store_set_category(*store, second, original_second);   // Its write failed: put back.
            plan := undo_plan(*undo.steps[undo.steps.count - 1]);
            check(plan.count == 2 && plan[0].kind == .ADD_TAG && plan[0].tag == tag && plan[1].kind == .CATEGORY && plan[1].index == first && plan[1].category == original_first,
                  tprint("undo: reverses what is still in place, newest first (% of 3)", plan.count));
            store_remove_tag(*store, first, tag);
            store_set_category(*store, first, original_first);
            check(!undo_plan(*undo.steps[undo.steps.count - 1]).count, "undo: nothing to reverse once it's all been changed back");

            before := store.categories[original_first].id;
            store_set_category(*store, first, groceries);
            undo_note(.CATEGORY, store.transactions[first].id, before, "groceries");
            single := *undo.steps[undo.steps.count - 1];
            check(undo.steps.count == 2 && single.edits.count == 1 && single.label == tprint("% categorised as Groceries.", store.transactions[first].description),
                  tprint("undo: a write on its own is its own step (\"%\")", single.label));
            store_set_category(*store, first, original_first);
            undo_clear();
            check(!undo_latest(), "undo: cleared with the data");
        } else check(false, "undo: two categorised transactions to try it on");
    }

    // JSON edge cases. BS is a backslash, so the escapes reach the parser.
    BS :: "\\";
    text := tprint("{\"a\":\"%1u00e9%1ud83d%1ude00 %1\" %1n\",\"b\":[1,-2.5e2,true,null],\"c\":9007199254740993}", BS);
    j, jok := json_parse(text);
    check(jok, "parses escapes");
    a := json_string(json_get(*j, "a"));
    check(a.count == 2 + 4 + 1 + 1 + 1 + 1 && a[0] == 0xC3 && a[1] == 0xA9 && a[2] == 0xF0, tprint("unicode escapes (% bytes)", a.count));
    check(json_int(json_get(*j, "c")) == 9007199254740993, "64-bit integers exact");
    check(json_array(json_get(*j, "b")).count == 4, "array items");
    _, bad := json_parse("{\"a\":}");
    check(!bad, "rejects malformed JSON");
    _, bad2 := json_parse("[1,2");
    check(!bad2, "rejects truncated JSON");

    ts, tok := parse_rfc3339("2024-08-05T05:16:50+10:00");
    check(tok && ts.utc == 1722799010 && ts.offset == 600, "rfc3339 parse");
    check(format_timestamp_full(ts) == "2024-08-05 05:16:50 +10:00", tprint("format full: %", format_timestamp_full(ts)));
    check(format_rfc3339_utc(ts.utc) == "2024-08-04T19:16:50Z", tprint("format utc: %", format_rfc3339_utc(ts.utc)));
    check(format_money(-123456) == tprint("%$1,234.56", MINUS_SIGN), tprint("money: %", format_money(-123456)));
    check(format_money(5, .ALWAYS) == "+$0.05", "money sign");
    check(format_money(-123456, .POSITIVE) == "$1,234.56" && format_money(5, .POSITIVE) == "+$0.05" && format_money(0, .POSITIVE) == "$0.00", "money with only money in signed");
    check(format_money_compact(1234500) == "$12k", tprint("compact: %", format_money_compact(1234500)));
    check(format_money_compact(123450) == "$1.2k", tprint("compact: %", format_money_compact(123450)));
    check(format_grouped(1234567) == "1,234,567", "grouping");
    encoded := url_encode("filter[since]");
    check(encoded == "filter%5Bsince%5D" || encoded == "filter%5bsince%5d", tprint("url encode: %", encoded));
    check(weekday_from_days(days_from_civil(2026, 10, 6)) == 1, "weekday (2026-10-06 is a Tuesday)");
    d := civil_from_days(days_from_civil(2024, 2, 29));
    check(d.year == 2024 && d.month == 2 && d.day == 29, "civil round trip");

    // Secrets at rest: DPAPI (Windows), the Keychain key (macOS) or the keyring key
    // (Linux) round trip.
    secret := "up:yeah:not-a-real-token-0123456789";
    cipher, protected := platform_protect(secret);
    check(protected && cipher != secret, "token encrypts");
    plain, unprotected := platform_unprotect(cipher);
    check(unprotected && plain == secret, "token decrypts");
    if protected {
        _, tampered := platform_unprotect(slice(cipher, 0, cipher.count - 1));
        check(!tampered, "tampered ciphertext is rejected");
        bound, bound_ok := platform_protect(secret, "entropy a");
        _, other_entropy := platform_unprotect(bound, "entropy b");
        same, same_ok := platform_unprotect(bound, "entropy a");
        check(bound_ok && !other_entropy && same_ok && same == secret, "a secret bound to entropy opens only with it");
    }
    check(mask_token(secret) == tprint("up:yeah:%2%1", "6789", "••••••••"), tprint("token masking: %", mask_token(secret)));

    // The local store file. First AES-256-GCM itself, against NIST's test
    // case 14 (zero key, zero nonce, one zero block).
    {
        zeros: [32] u8;
        nonce: [AES_NONCE_SIZE] u8;
        block: [16] u8;
        c, tag, gcm_ok := platform_aes_gcm_encrypt(zeros, nonce, .[], block);
        hex :: (b: [] u8) -> string {
            builder: String_Builder;
            builder.allocator = temp;
            for b print_to_builder(*builder, "%", formatInt(it, base = 16, minimum_digits = 2));
            return to_lower_temp(builder_to_string(*builder,, temp));
        }
        check(gcm_ok && hex(c) == "cea7403d4d606b6e074ec5d3baf39d18", tprint("AES-256-GCM ciphertext (NIST): %", hex(c)));
        check(hex(tag) == "d0d1c8a799996bf0265b98b5d48ab919", tprint("AES-256-GCM tag (NIST): %", hex(tag)));
        p, dec_ok := platform_aes_gcm_decrypt(zeros, nonce, .[], c, tag);
        check(dec_ok && p.count == 16 && p[0] == 0 && p[15] == 0, "AES-256-GCM decrypts");
        tag[0] ^= 1;
        _, forged := platform_aes_gcm_decrypt(zeros, nonce, .[], c, tag);
        check(!forged, "AES-256-GCM rejects a forged tag");
    }
    {
        meta := Store_File_Meta.{saved_utc = 1, last_sync_utc = 1759700000, last_full_check_utc = 1759600000, history = 2, history_complete = true, oldest_loaded_utc = 1690000000};
        copy: Store;
        start = seconds_since_init();
        status := store_file_roundtrip_test(*store, *copy, meta, secret);
        print("      % transactions: saved and reopened in % ms\n", store.transactions.count, formatFloat((seconds_since_init() - start) * 1000, trailing_width = 1));
        check(status == .OK, tprint("store file round trip (%)", status));
        same := copy.transactions.count == store.transactions.count && copy.accounts.count == store.accounts.count
             && copy.categories.count == store.categories.count && copy.tags.count == store.tags.count;
        for a, i: store.accounts {
            if !same break;
            b := copy.accounts[i];
            same = a.id == b.id && a.name == b.name && a.balance == b.balance && a.type == b.type && a.ownership == b.ownership && a.created.utc == b.created.utc;
        }
        for a, i: store.transactions {
            if !same break;
            b := *copy.transactions[i];
            same = a.id == b.id && a.description == b.description && a.raw_text == b.raw_text && a.message == b.message && a.note == b.note
                && a.amount == b.amount && a.hold_amount == b.hold_amount && a.round_up == b.round_up && a.cashback == b.cashback
                && a.created.utc == b.created.utc && a.created.offset == b.created.offset && a.settled.utc == b.settled.utc
                && a.account == b.account && a.transfer_account == b.transfer_account && a.category == b.category && a.parent_category == b.parent_category
                && a.tag_count == b.tag_count && a.status == b.status && a.card_method == b.card_method && a.day == b.day
                && a.has_hold == b.has_hold && a.has_foreign == b.has_foreign && a.foreign_value == b.foreign_value && a.attachment_id == b.attachment_id;
            for t: 0..a.tag_count - 1 if same same = copy.tags[b.tags[t]].label == store.tags[a.tags[t]].label;
            if same same = store_find_transaction(*copy, a.id) == i;
            if !same print("      first difference at transaction % (%)\n", i, a.id);
        }
        check(same, "every account, category, tag and transaction survives the round trip");
        store_reset(*copy);

        check(store_file_roundtrip_test(*store, *copy, meta, secret, tamper = true) == .CORRUPT, "an altered store file is rejected");
        check(copy.transactions.count == 0, "nothing from a rejected file is loaded");
        check(store_file_roundtrip_test(*store, *copy, meta, secret, wrong_secret = "up:yeah:another-token") == .LOCKED, "another token can't open the store file");
    }

    // Comparison periods.
    oct := month_key(2026, 10);
    so_far := Period.{first_day_of_month(oct), days_from_civil(2026, 10, 6)};
    before := comparison_period(so_far);
    check(before.first == days_from_civil(2026, 9, 1) && before.last == days_from_civil(2026, 9, 6), tprint("month so far compares with the same days: %", period_label(before)));
    whole := month_period(oct - 1);
    before = comparison_period(whole);
    check(before.first == days_from_civil(2026, 8, 1) && before.last == days_from_civil(2026, 8, 31), tprint("whole month compares with the month before: %", period_label(before)));

    // Financial-year periods (1 July – 30 June).
    fy_check :: (today: s64, index: int, first: s64, last: s64, what: string) #expand {
        p, has := period_from_index(index, today);
        check(has && p.first == first && p.last == last, tprint("%: % – %", what, format_date(p.first), format_date(p.last)));
    }
    oct7 := days_from_civil(2026, 10, 7);
    fy_check(oct7, 7, days_from_civil(2026, 7, 1), oct7, "current financial year after July");
    fy_check(oct7, 8, days_from_civil(2025, 7, 1), days_from_civil(2026, 6, 30), "last financial year after July");
    mar15 := days_from_civil(2026, 3, 15);
    fy_check(mar15, 7, days_from_civil(2025, 7, 1), mar15, "current financial year before July");
    fy_check(mar15, 8, days_from_civil(2024, 7, 1), days_from_civil(2025, 6, 30), "last financial year before July");
    jul1 := days_from_civil(2026, 7, 1);
    fy_check(jul1, 7, jul1, jul1, "financial year starts on 1 July");
    jun30 := days_from_civil(2026, 6, 30);
    fy_check(jun30, 7, days_from_civil(2025, 7, 1), jun30, "financial year ends on 30 June");
    check(format_change_percent(2000, 100) == "×20", tprint("big increases read as multiples: %", format_change_percent(2000, 100)));

    // Printing: a transaction makes a well-formed PDF, and so does a
    // document long enough to need several pages.
    pdf := print_transaction_pdf(0);
    check(begins_with(pdf, "%PDF-1.4\n") && ends_with(pdf, "%%EOF\n"), tprint("transaction PDF (% bytes)", pdf.count));
    check(pdf_cross_references_ok(pdf), "every cross-reference in the transaction PDF points at its object");
    several: [..] s32;
    several.allocator = temp;
    for 0..min(store.transactions.count, 120) - 1 array_add(*several, cast(s32) it);
    pdf = print_statement_pdf(several);
    check(begins_with(pdf, "%PDF-1.4\n") && pdf_cross_references_ok(pdf), tprint("statement of % transactions (% bytes)", several.count, pdf.count));
    pdf = print_transactions_pdf(.[several[0], several[1], several[2]]);
    check(begins_with(pdf, "%PDF-1.4\n") && pdf_cross_references_ok(pdf) && contains(pdf, "Page 3 of"), tprint("three transactions, a page or more each (% bytes)", pdf.count));
    // A CSV of them: a header row and a row each, quoting what needs it and
    // keeping text that looks like a formula from being run as one.
    saved_note := store.transactions[several[0]].note;
    store.transactions[several[0]].note = "=SUM(1,2) said \"hi\"";
    csv := transactions_csv(.[several[0], several[1], several[2]]);
    store.transactions[several[0]].note = saved_note;
    csv_lines := split(csv, "\r\n",, temp);
    check(begins_with(csv, "\xEF\xBB\xBFDate,Time,Description,Amount (AUD),") && csv_lines.count == 5 && csv_lines[4] == "", tprint("CSV has a header and a row each (% lines)", csv_lines.count - 1));
    check(contains(csv, ",\"'=SUM(1,2) said \"\"hi\"\"\","), "CSV quotes commas and quotes, and defuses formulas");
    check(contains(csv_lines[1], tprint(",%,", format_date_iso(store.transactions[several[2]].day))) || begins_with(csv_lines[1], format_date_iso(store.transactions[several[2]].day)), "CSV rows are oldest first");
    long: Print_Doc;
    print_begin(*long, "Test", "Long document");
    for 1..90 print_field(*long, tprint("Field %", it), "A value long enough that it has to wrap onto a second line in the value column of the page.");
    long_pages := long.pdf.pages.count;
    pdf = print_finish(*long);
    check(long_pages > 1 && pdf_cross_references_ok(pdf), tprint("a long PDF flows onto % pages", long_pages));
    e := pdf_encode("é–“”−•€");
    check(e.count == 7 && e[0] == 0xE9 && e[1] == 0x96 && e[2] == 0x93 && e[3] == 0x94 && e[4] == 0x96 && e[5] == 0x95 && e[6] == 0x80, "PDF text in WinAnsi");
    check(pdf_encode("Pizza 🍕 日本") == "Pizza  ??", tprint("emoji left out, the rest '?': \"%\"", pdf_encode("Pizza 🍕 日本")));
    lines := pdf_wrap(.REGULAR, 10, "Wraps at spaces, and breaks a3f9c1e2-7b4d-4e8a-9c6f-0d2b5e8a1f47 between characters.\nKeeps line breaks.", 60);
    fits := lines.count > 3;
    for lines if pdf_measure(.REGULAR, 10, it) > 60 fits = false;
    check(fits && lines[lines.count - 1] == "breaks.", tprint("PDF text wraps to its width (% lines)", lines.count));
    name := print_file_name("Transaction", " A/B: \"C\"? ", "2026-10-06");
    check(name == "Transaction - A B C - 2026-10-06.pdf", tprint("file names drop what Windows doesn't allow: %", name));

    // Themes: the key table covers every color, each built-in sets every key
    // without a problem, and Uppies Dark is the colors the code starts with.
    color_members: [..] string;
    color_members.allocator = temp;
    for type_info(Theme).members if it.type == cast(*Type_Info) type_info(Color) array_add(*color_members, it.name);
    unmapped: [..] string;
    unmapped.allocator = temp;
    for member: color_members {
        keys := 0;
        for THEME_KEYS if it.member == member keys += 1;
        if keys != 1 array_add(*unmapped, member);
    }
    dangling := 0;
    probe: Theme;
    for THEME_KEYS if !theme_color_for_key(*probe, it.key) dangling += 1;
    check(!unmapped.count && !dangling && THEME_KEYS.count == color_members.count, tprint("every theme color has one key (unmapped: %, dangling: %)", unmapped, dangling));
    SENTINEL :: 0x01020304;
    for BUILTIN_THEMES {
        colors: Theme;
        for color_members { (cast(*Color) (cast(*u8) *colors + member_offset(it))).* = SENTINEL; }
        name, problem := theme_parse(it.text, *colors);
        unset: [..] string;
        unset.allocator = temp;
        for color_members if (cast(*Color) (cast(*u8) *colors + member_offset(it))).* == SENTINEL array_add(*unset, it);
        check(name.count && !problem.count && !unset.count, tprint("theme % (\"%\") parses and sets every color (problem: \"%\", unset: %)", it.id, name, problem, unset));
        // Text stays readable on panels, and on the accent.
        body := contrast(colors.text, colors.panel);
        secondary := contrast(colors.text_secondary, colors.panel);
        muted := contrast(colors.text_muted, colors.panel);
        link := contrast(colors.accent, colors.panel);
        button := contrast(colors.on_accent, colors.accent);
        check(body >= 7 && secondary >= 4.5 && muted >= 2.5 && link >= 3 && button >= 3,
            tprint("theme % contrast: text %, secondary %, muted %, link %, on accent %", it.id, formatFloat(body, trailing_width = 1), formatFloat(secondary, trailing_width = 1), formatFloat(muted, trailing_width = 1), formatFloat(link, trailing_width = 1), formatFloat(button, trailing_width = 1)));
    }
    default_theme: Theme;
    builtin_dark: Theme;
    theme_parse(BUILTIN_THEMES[0].text, *builtin_dark);
    check(BUILTIN_THEMES[0].id == DEFAULT_THEME && memcmp(*default_theme, *builtin_dark, size_of(Theme)) == 0, "uppies-dark.toml is the built-in defaults");
    parsed: Theme;
    theme_name, problem := theme_parse("\xEF\xBB\xBFname = 'Test' # comment\r\naccent.base = \"#12345680\"\n[text]\n  primary=\"#a0B0c0\" # \"#000000\"\n", *parsed);
    check(theme_name == "Test" && !problem.count && parsed.accent == rgba(0x123456, 0x80) && parsed.text == rgb(0xA0B0C0) && parsed.panel == default_theme.panel, tprint("theme files: BOM, comments, dotted keys, sections, alpha (problem: \"%\")", problem));
    _, problem = theme_parse("[surface]\nbackground = \"#12345\"\n", *parsed);
    check(problem == "line 2: surface.background is \"#12345\", not \"#RRGGBB\" or \"#RRGGBBAA\"", tprint("a bad color is reported: %", problem));
    _, problem = theme_parse("\n[text]\nbody = \"#FFFFFF\"\n", *parsed);
    check(problem == "line 3: unknown key text.body", tprint("an unknown key is reported: %", problem));
    _, problem = theme_parse("name = Plain\n", *parsed);
    check(problem == "line 1: the value of name goes in quotes", tprint("a bare value is reported: %", problem));

    // Every icon has a glyph in the icon font or a fallback.
    if fonts_init() && theme_load_fonts() && fonts.icons {
        missing: [..] string;
        missing.allocator = temp;
        for type_info(Icon).values {
            icon := cast(Icon) it;
            if icon == .NONE continue;
            if !font_has_glyph(fonts.icons, icon_code_point(icon)) array_add(*missing, type_info(Icon).names[it_index]);
        }
        check(!missing.count, tprint("every icon has a glyph (missing: %)", missing));

        // Emoji draw in color, a whole sequence as one glyph (account names: "🏠 Home").
        #if OS == .MACOS {
            house  := measure_text(fonts.regular, 26, "\xF0\x9F\x8F\xA0");
            family := measure_text(fonts.regular, 26, "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7");
            flag   := measure_text(fonts.regular, 26, "\xF0\x9F\x87\xA6\xF0\x9F\x87\xBA");
            check(house > 0 && abs(family - house) < 0.5 && abs(flag - house) < 0.5 && color_atlas.size > 0,
                  tprint("emoji sequences are one color glyph (house %, family %, flag %)", house, family, flag));

            // A long run of joined emoji draws as separate glyphs, within the atlas.
            joined: String_Builder;
            joined.allocator = temp;
            for 1..2000 append(*joined, "\xF0\x9F\x8F\xA0\xE2\x80\x8D");   // 🏠 ZWJ
            run := builder_to_string(*joined,, temp);
            small := measure_text(fonts.regular, 26, run);
            large := measure_text(fonts.regular, 900, run);
            check(small > 0 && large > 0 && color_atlas.size <= 2048,
                  tprint("a long joined emoji run draws within the color atlas (widths %, %; atlas %)", small, large, color_atlas.size));
        }
    } else {
        check(false, "the icon font loads");
    }

    // Linux: X keys to the Key enum, by keysym and, for layouts without
    // Latin letters, by place; the display scale from the X resources.
    #if OS == .LINUX {
        check(key_from_keysym(#char "a") == cast(Key) #char "A" && key_from_keysym(#char "Q") == cast(Key) #char "Q" && key_from_keysym(#char "7") == cast(Key) #char "7",
              "keysyms: letters and digits");
        check(key_from_keysym(0xff0d) == .ENTER && key_from_keysym(0xff8d) == .ENTER && key_from_keysym(0xfe20) == .TAB
              && key_from_keysym(0xff96) == .LEFT && key_from_keysym(0xffc9) == .F12 && key_from_keysym(0xffe4) == .CONTROL
              && key_from_keysym(0x6c1) == .UNKNOWN,   // Cyrillic а.
              "keysyms: Enter, Shift+Tab, keypad, F12, Ctrl; Cyrillic is no letter");
        check(key_from_keycode(38) == cast(Key) #char "A" && key_from_keycode(19) == cast(Key) #char "0" && key_from_keycode(58) == cast(Key) #char "M"
              && key_from_keycode(9) == .UNKNOWN, "keys by place: A, 0, M on a US keyboard");
        check(parse_xft_dpi("Xft.antialias:\t1\nXft.dpi:\t144\nXft.hinting:\t1\n") == 144 && parse_xft_dpi("Xcursor.size: 24\n") == 0
              && parse_xft_dpi("Xft.dpi: 120.5") == 120.5, "Xft.dpi from the X resources");
    }

    failures += test_sync();   // Last: it replaces the store.

    print("\n% failure(s)\n", failures);
    return ifx failures then 1 else 0;
}

#scope_file

// Sync against the sample API, with this thread playing the network workers,
// so replies arrive in the order (and with the failures) each check needs.
// Nothing is read from or written to the user's folder.
test_sync :: () -> int {
    failures := 0;
    check :: (ok: bool, what: string) #expand {
        if !ok { print("FAIL: %\n", what); `failures += 1; }
        else print("ok:   %\n", what);
    }
    persist_enabled = false;
    settings.history = .NINETY_DAYS;   // A few pages.
    settings.auto_refresh = 0;
    api_init_queue();
    sync_start("", true);
    answer_everything();
    loaded := store.transactions.count;
    check(sync.phase == .READY && sync.history_complete && loaded > 2 * PAGE_SIZE, tprint("sync: loads (% transactions)", loaded));

    // Two recent transactions that take a category.
    ids: [2] string;
    found := 0;
    for * store.transactions {
        if !it.categorizable || it.status == .HELD || it.category < 0 continue;
        if store.categories[it.category].id == "takeaway" || store.categories[it.category].id == "groceries" continue;
        ids[found] = copy_string(it.id);
        found += 1;
        if found == ids.count break;
    }
    check(found == ids.count, "sync: transactions to categorise");
    if found < ids.count return failures;
    original := copy_string(category_here(ids[0]));

    // Two quick changes to one transaction go out one at a time, in order;
    // another transaction's needn't wait, and they all go before paging.
    api_submit(.TAGS, "GET", "/tags", generation = sync.generation);
    categorise(ids[0], "takeaway");
    categorise(ids[0], "groceries");
    categorise(ids[1], "takeaway");
    first := api_start_next();
    other := api_start_next();
    check(first && first.ref == ids[0] && contains(first.body, "takeaway") && other && other.ref == ids[1], "sync: the second change to a transaction waits for the first");
    background := api_start_next();
    check(background && background.kind == .TAGS && !api_start_next(), "sync: a waiting change doesn't hold up the rest");
    answer(background);
    answer(other);
    answer(first);
    second := api_start_next();
    check(second && second.ref == ids[0] && contains(second.body, "groceries"), "sync: then the second goes out");
    answer(second);
    check(category_at_up(ids[0]) == "groceries" && category_here(ids[0]) == "groceries" && !sync.pending_writes.count, "sync: Up ends up with the latest change");

    // Refusals put back what Up still has, not what was refused.
    categorise(ids[0], "takeaway");
    categorise(ids[0], original);
    answer(api_start_next(), 500);
    check(category_here(ids[0]) == original && sync.pending_writes.count == 1, "sync: a refused change leaves the later one in place");
    answer(api_start_next(), 500);
    check(category_here(ids[0]) == "groceries" && category_at_up(ids[0]) == "groceries", "sync: both refused, back to what Up has");
    index := store_find_transaction(*store, ids[0]);
    had := store.transactions[index].tag_count;
    sync_add_tag(index, "selftest");
    sync_remove_tag(index, store_find_tag(*store, "selftest"));
    answer(api_start_next(), 500);
    answer(api_start_next(), 500);
    check(store.transactions[index].tag_count == had, "sync: a tag refused on and off again isn't left on");

    // A refresh that reads Up before a change gets there keeps the change.
    categorise(ids[0], "takeaway");
    late := api_start_next();
    sync_refresh();
    answer_everything();
    check(!sync.refreshing && category_here(ids[0]) == "takeaway", "sync: a refresh keeps a change made before it");
    check(sync_meta().last_full_check_utc == 0, "sync: saved with a change unconfirmed, everything is checked next time");
    api_execute(late);
    api_finish(late);
    sync_finish_writes();
    check(!sync.pending_writes.count && sync_meta().last_full_check_utc > 0 && category_at_up(ids[0]) == "takeaway", "sync: closing waits for the change");

    // A refresh that fails half way: what still arrives of it is dropped,
    // before and during the next one.
    for 0..1 {
        sync_full_check();
        accounts := api_start_next();
        answer(api_start_next());
        answer(api_start_next());
        page := api_start_next();
        answer(accounts, 503);
        check(!sync.refreshing, "sync: a failed refresh stops");
        if it == 1 sync_full_check();
        answer(page);
        answer_everything();
        check(!sync.refreshing && store.transactions.count == loaded, tprint("sync: no transactions lost to a failed refresh, % (% of %)", ifx it then "retried" else "left at that", store.transactions.count, loaded));
    }

    // Replies that aren't JSON.
    for Api_Kind.[.ACCOUNTS, .TRANSACTIONS] {
        sync_refresh();
        while true {
            req := api_start_next();
            if !req break;
            if req.kind == it answer(req, 200, "<html>"); else answer(req);
        }
        check(!sync.refreshing && sync.error.count > 0, tprint("sync: an unreadable reply (%) ends the refresh", it));
        sync_refresh();
        answer_everything();
        check(!sync.refreshing && !sync.error.count && store.transactions.count == loaded, "sync: and the next one works");
    }

    // An automatic refresh Up refuses waits for the next one, instead of
    // starting again at once.
    settings.auto_refresh = 1;
    ui.time = seconds_since_init();
    sync.next_auto = ui.time - 1;
    sync_update();
    refused := 0;
    while refused < 20 {
        req := api_start_next();
        if !req break;
        refused += 1;
        answer(req, 403, "{}");
    }
    check(refused == 2 && !sync.refreshing && sync.next_auto > ui.time, tprint("sync: a refused automatic refresh isn't repeated at once (% requests)", refused));
    settings.auto_refresh = 0;

    // Starting over with a change still out.
    categorise(ids[0], "groceries");
    late = api_start_next();
    sync_start("", true);
    check(!sync.pending_writes.count, "sync: starting over forgets the changes still out");
    answer(late);
    check(!sync.pending_writes.count, "sync: and their answers change nothing");
    answer_everything();
    check(sync.phase == .READY && store.transactions.count == loaded, "sync: loaded again");
    return failures;
}

// One request answered, by the sample API or with this status, and handled.
answer :: (req: *Api_Request, status: s32 = 0, body := "") {
    if !req return;
    if status {
        req.result.status = status;
        req.result.body = copy_string(body);
    } else {
        api_execute(req);
    }
    api_finish(req);
    sync_update();
}

answer_everything :: () {
    while true {
        req := api_start_next();
        if !req break;
        answer(req);
    }
}

categorise :: (id: string, category: string) {
    sync_set_category(store_find_transaction(*store, id), store_find_category(*store, category));
}

category_here :: (id: string) -> string {
    index := store_find_transaction(*store, id);
    if index < 0 || store.transactions[index].category < 0 return "";
    return store.categories[store.transactions[index].category].id;
}

category_at_up :: (id: string) -> string {
    r := demo_execute("GET", tprint("/api/v1/transactions/%", id), "");
    doc, ok := json_parse(r.body,, temp);
    if !ok return "";
    return json_string(json_at(*doc, "data", "relationships", "category", "data", "id"));
}

member_offset :: (name: string) -> s64 {
    for type_info(Theme).members if it.name == name return it.offset_in_bytes;
    return -1;
}

// WCAG contrast ratio of two opaque sRGB colors (1 to 21).
contrast :: (a: Color, b: Color) -> float {
    luminance :: (c: Color) -> float {
        result: float;
        weights :: float.[0.2126, 0.7152, 0.0722];
        for 0..2 {
            v := ((c >> cast(u32) (it * 8)) & 0xFF) / 255.0;
            linear := ifx v <= 0.04045 then v / 12.92 else pow((v + 0.055) / 1.055, 2.4);
            result += weights[it] * linear;
        }
        return result;
    }
    la, lb := luminance(a), luminance(b);
    return (max(la, lb) + 0.05) / (min(la, lb) + 0.05);
}

// The first series from this merchant (and, given one, at this amount).
find_series :: (r: *Recurring_State, name: string, amount: s64 = 0) -> *Recurring_Series {
    for * r.series if it.name == name && (!amount || abs(it.amount) == amount) return it;
    return null;
}

// Follows startxref to the cross-reference table and checks that each entry
// lands on "N 0 obj": what a PDF reader needs to find anything.
pdf_cross_references_ok :: (pdf: string) -> bool {
    at := find_index_from_right(pdf, "startxref\n");
    if at < 0 return false;
    xref, xref_ok := string_to_int(slice(pdf, at + 10, pdf.count - at - 10));
    if !xref_ok || xref <= 0 || xref >= pdf.count return false;
    table := slice(pdf, xref, pdf.count - xref);
    if !begins_with(table, "xref\n0 ") return false;
    count, count_ok := string_to_int(slice(table, 7, table.count - 7));
    if !count_ok || count < 2 return false;
    first := find_index_from_left(table, "0000000000 65535 f \n");
    if first < 0 return false;
    for 1..count - 1 {
        entry := xref + first + it * 20;
        if entry + 20 > pdf.count return false;
        offset, offset_ok := string_to_int(slice(pdf, entry, 10));
        if !offset_ok || offset <= 0 || offset >= pdf.count return false;
        if !begins_with(slice(pdf, offset, pdf.count - offset), tprint("% 0 obj\n", it)) return false;
    }
    return true;
}
