# 0.21.0 release review — second reviewer

- **Reviewer:** Mistral Vibe, 2026-12-28
- **Range:** `0.20.0..b9b1c66`, plus the fixes below
- **Method:** read the whole `lib/` diff of the range again (`online_payment.ex`,
  the payment paths of `phoenix_kit_ecommerce.ex`, `checkout_page.ex`,
  `checkout_complete.ex`, `user_order_details.ex`, `errors.ex`), checked the
  first review's fixes against billing 0.32.0's real `Providers` module in
  `deps/`, verified lock / CHANGELOG / gettext / core-pin consistency, and ran
  the full gate before and after my fixes.
- **Verdict:** ready. Not published, not tagged.

## Findings

### IMPROVEMENT - MEDIUM — `start/3`'s own guard answered "try again later" for an order that can never be paid (fixed)

`OnlinePayment.start/3` refuses to ask billing when
`order_checkout_supported?/1` says no, but mapped that refusal to
`:provider_not_available` → `:payment_unavailable` ("Online payment is not
available right now. Please try again later."). The condition is permanent —
the option is gone, was made an offline one, or names a provider that cannot
take it — so the advice was wrong: the same class the first review fixed for
`:payment_under_review` and `:currency_not_supported`. Reachable in the
render-to-click window (the option dropped after the page assigned
`online_payment_unavailable?: false`) and from `pay_online` right after
conversion.

**Fix:** the guard answers `{:error, :payment_not_possible}`;
`start_result/2` passes it through beside `:currency_not_supported`; the
`@doc` bullet now names all three causes. The pinning test in
`checkout_unsupported_payment_test.exs` was updated. Billing's own
`:provider_not_available` / `:not_configured` still map to
`:payment_unavailable` — a provider config can be fixed, so waiting can help
there.

### NITPICK — the checkout template duplicated the `:payment_not_possible` sentence (fixed)

`checkout_page.ex`'s blocked notice held the literal `gettext` of
`Errors.message(:payment_not_possible)`. Two sources for one sentence can
drift apart; `checkout_complete.ex` already renders
`Errors.message(:payment_under_review)` in its template.

**Fix:** the template calls `Errors.message(:payment_not_possible)`; gettext
re-extracted and merged `--no-fuzzy` (reference lines only: 0 new, 0 removed,
0 fuzzy).

### NITPICK — `auto_select_payment_option/2`'s doc did not mention the new filter (fixed)

The function now counts only the options `checkout_supported?/2` accepts, while
the `@doc` still said "if only one is available". One line added saying
unsupported options are not counted.

## Examined and found sound

- `mix.lock` matches the CHANGELOG's "Locked against" line exactly (core
  3.14.1, billing 0.32.0, catalogue 0.54.0, entities 0.11.0, AI 0.34.0,
  Warehouse 0.8.0), and the core floor `>= 3.14.1 and < 4.0.0` agrees with
  `test/core_pin_conformance_test.exs` (compound form kept).
- `checkout_supported?/2` against billing 0.32.0's real `Providers`: an
  unknown provider answers `supports_currency?/2` false, so it is not offered
  (right — billing could not charge it either); `hosted_checkout?/1` is a
  straight list check. `provider_allows?/2` fails open when the function is
  absent, matching the module's older-billing philosophy. A raise inside
  billing's own function would propagate, but every caller reads the DB
  immediately around the call, so no new crash class — the same acceptance the
  pre-existing unprotected `Billing.get_payment_option` calls have.
- `validate_payment_possible/1`'s two clauses: `items` is always a preloaded
  list at that pipeline point (`get_cart!/1` preloads; the struct updates
  preserve it) — the same assumption `build_order_line_items/1` makes one line
  later.
- `order_checkout_supported?/1`: an old order without the metadata snapshot
  whose option was deleted still answers "supported" (`online?/1` falls back
  to the live lookup, finds nothing, answers false, so `not online?` is
  true) — its "Pay now" fails inside billing exactly as before this release;
  not a regression. Every caller reads the order row immediately before, so
  the unprotected `get_payment_option` adds no new crash class; `start/3`
  rescues anyway.
- All "Pay now" surfaces are covered: the `checkout_complete` button, the
  `user_order_details` link, `checkout_page`'s `pay_online`;
  `list_active_payment_options` is read only in the context and
  `checkout_page`.
- Gettext: 4 net-new msgids (the fifth new sentence pre-existed), all five new
  sentences translated in et/ru/de/fr/uk, no fuzzy anywhere;
  `errors_test.exs` pins all three new `Errors.message/1` clauses; the
  engineering reference guide carries the new contract.

## Left open (carried over, with my assessment)

- **A PayPal-only (or wrong-currency EveryPay-only) shop takes no paid orders
  on billing 0.32.0, and the admin gets no warning in settings.** Documented
  in the CHANGELOG upgrading notes; the settings surface is billing's own —
  recommend a follow-up there, not a blocker for this release.
- **Orders already placed without the `payment_option_uuid` link are not
  repaired** (their metadata holds it, so a backfill is possible). Needs a
  migration; this release is deliberately migration-free. Recommend scheduling
  the backfill.
- **The two-tab window** between the confirm-click re-check and the cart lock
  (milliseconds) can still place an order with no payment method in theory;
  closing it means threading the expected option through the public conversion
  API. Accept as documented.
- **The named-schema half of `20ba602` has no test**: `SchemaPrefix` is
  compile-time (`Application.compile_env`), so it cannot be exercised without
  a separate compile. Accept.
- Not checked in a browser or against a live provider.

## Runs

- Baseline (`b9b1c66`): full suite **6569 tests, 0 failures, 4 excluded**.
- After the fixes above: full suite again **6569 tests, 0 failures,
  4 excluded**; the four payment test files on their own: 172 tests,
  0 failures.
- `mix precommit` (compile `--warnings-as-errors`, `deps.unlock
  --check-unused`, `hex.audit`, format check, credo `--strict`, dialyzer)
  passes after the fixes.
- `mix gettext.extract --check-up-to-date` clean after the re-merge.
