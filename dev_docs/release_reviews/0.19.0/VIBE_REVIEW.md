# 0.19.0 release review

- **Reviewer:** Mistral Vibe, 2026-12-20
- **Range:** `0.18.0..cd16ef7` (main at the 0.19.0 bump), read after
  `CLAUDE_REVIEW.md` in this directory; what that review covers is not repeated.
- **Method:** an independent verification pass before publish: the gate run twice
  (baseline, then with this review's fix), the release metadata and every doc
  claim checked against the diff and the lockfile, the security-sensitive new
  code (the guest account link) re-read, and the items the earlier review left
  open re-examined in the code.
- **Verdict:** ready to publish with the fix below in. One real inconsistency
  found and fixed (the open MEDIUM of the earlier review), one CHANGELOG
  imprecision corrected, the engineering guide updated. The remaining open items
  are UX nitpicks deliberately left for after the release (below).
- **Fixes:** in the commit that carries this document.

## Findings

### IMPROVEMENT - MEDIUM — the conversion read the shipping method twice (fixed)

The item `CLAUDE_REVIEW.md` left open is real, and the seam is wider than
"milliseconds" suggests. In `do_convert_cart_to_order/2` the pickup rule
(`validate_billing_completeness/2`) reads the method from the cart struct loaded
when the conversion locked it, but `apply_checkout_shipping_country/2` reloads
the cart with `get_cart!/1` before `build_order_line_items/1` reads the method
again — so an admin edit of the method row in between (unticking "Pickup") could
produce an order placed with no address whose shipping line says `"pickup" =>
false`.

Two facts from the code narrow the window to exactly that scenario, and both are
now documented in the guide: the conversion holds the cart row lock from the
status flip to the commit (the flip's `UPDATE` runs inside the conversion's
transaction), so a cross-tab method switch or a method delete blocks until the
conversion is done; only an `UPDATE` of the method row itself — the admin's flag
edit — lands inside the window.

**Fix:** `apply_checkout_shipping_country/2` keeps the method struct it was
given across its reload, while the reloaded cart's `shipping_method_uuid` still
matches it. Without a race the reload returns the same row, so the change is a
no-op; with one the conversion keeps its snapshot and the edit applies to the
next order. The availability gate (`selected_shipping_method_available?/1`)
still re-reads the row itself, so a method made ineligible in between still
refuses the conversion, and the uuid guard leaves a switched or deleted method
to the fresh read. `preview_checkout_totals/2`, the function's other caller,
gets the same snapshot semantics.

**Test:** "the address rule and the order line read the method once, even when
it changes mid-conversion" in `shipping_pickup_test.exs`. A test-only trigger
(the DDL-rolls-back pattern of `ClaimControllerTest`) flips the method's pickup
flag on the cart UPDATE that follows the billing rule's read — a deterministic
admin edit inside the window. The test fails without the fix (`line["pickup"]`
comes back `false` on an order placed with no address) and passes with it.

### NITPICK — CHANGELOG: `OrderTools.tools/2` keeps one flag (fixed)

The entry said `API.tools/1`, `OrderTools.tools/2` and `CartTools.tools/2` "lose
their flag arguments". `OrderTools.tools/2` becomes `OrderTools.tools/1`: it
loses the confirmation flag but keeps its billing-availability flag
(`available?`). Reworded so a host reading the notes is not told a parameter is
gone that is still there.

### Docs (fixed)

The engineering guide's "Pickup shipping methods" row now states the one-read
contract of the conversion (above) and why the window is only the method row's
`UPDATE`.

## Verified sound (independent of the earlier review)

- **Gate, run twice.** Baseline `cd16ef7`: `mix precommit` clean; full suite
  6366 tests, 0 failures, 4 excluded (the usual dependency tags). With this
  review's fix: full suite again 6366 tests, 0 failures; the pickup, checkout,
  billing-profile and purchase-guard files re-run separately (98 + 20 tests,
  0 failures); `mix precommit` re-run clean.
- **Release metadata.** `@version` 0.19.0 single-sourced in `mix.exs`; the pin
  keeps the compound form `>= 3.13.0 and < 4.0.0`; the lockfile matches the
  CHANGELOG (core 3.13.0, billing 0.31.0, catalogue 0.52.0, entities 0.9.0,
  AI 0.33.0, Warehouse 0.8.0); the package file list covers `priv/gettext` and
  `priv/static`; the CHANGELOG date is today.
- **CHANGELOG claims checked against the code.** The removed functions
  (`API.confirmation_available?/1`, `API.markers/0`, `CartTools.gate_available?/0`,
  `CartTools.replay_available?/0`) are gone; the new public functions
  (`guest_account_mode/0`, `guest_account_choice?/0`, `guest_account_outcome/3`,
  `set_cart_shipping_city/2`, `cart_shipping_city/1`) exist; `:cart_not_found`
  has its `Errors.message/1` clause; `:order_page_poll` is read in
  `checkout_complete.ex`; `shop.cart_bar_changed` / `shop.admin_edit_button_changed`
  are logged in `settings.ex`.
- **Gettext.** The new strings of the release are in the `.pot` and translated in
  et, ru, de, fr and uk; no entry is fuzzy.
- **README.** The core floor, the `/checkout/account/` route, the log-filter
  example and the `shop_guest_account_mode` row match the code.
- **The guest account link re-read** (`GuestAccountClaim`,
  `Web.OrderAccountController`, the routes): token 32 random bytes stored only
  as SHA-256, compared with `secure_compare`, bound to the mailed address
  (`email_hash` re-checked against the locked order), single use under the order
  row lock, the account decided from the order's own email at redemption,
  registration-closed respected at redemption, one answer for every refusal, GET
  changes nothing, POST through the `:browser` pipeline (CSRF), privacy headers
  and the analytics skip in place, activity rows carry no PII. Lock order
  (address advisory, then invoices, then the order) matches billing's and cannot
  cycle with `put_claim/2`, which takes the order row alone.
- **`.dialyzer_ignore.exs`.** The two new entries are the same
  optional-dependency pattern as the existing `claim_controller.ex` one.

## Left open (deliberately, until after the release)

| Finding | Why open |
|---|---|
| The settings card still says "Admin API"; core 3.13 calls it "Private API (with a key)" | New strings need five translations; not worth the churn hours before publish. |
| The order page's reload hint appears only with `?payment=success`; without it polling stops silently after 15 minutes | The text shown stays true and polling is bounded; a template + gettext change pre-release. |
| A 0-priced pickup without `free_above_amount` shows "€0.00" with "Cheapest" rather than FREE | Display semantics of a 0 price is the owner's call; nothing is mischarged. |
| `toggle_guest_account_mode` writes the opposite of the page's state, not the submitted value | Older pattern (`toggle_require_phone` does the same); only a stale tab is affected. |
| The guest account GET card offers the button while sign-in links are off | The POST then refuses with the same answer as every refusal; no information leaks. |
| "Deliver to" stays shown while a pickup is selected | Deliberate: carrier pickup points need the city to search, and the city never reaches a pickup order. |
| `always` creates unconfirmed stub accounts even with `allow_registration` off | Unchanged 0.18 behaviour; changing what `always` means is the owner's decision (also open in `CLAUDE_REVIEW.md`). |
