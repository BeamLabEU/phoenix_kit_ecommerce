# PR #135 — Name the shipping method once in the order emails' delivery line

- **Author:** timujinne
- **State:** open at review time, head `3813c02`, merged on 2026-12-20 with the fix;
  builds on #134 (reads the `"pickup"` flag #134 writes) without containing its commits
- **Reviewer:** Claude, 2026-12-19, read as `3d5cefb...3813c02` and run merged onto
  `main` at `e1bd5b0` in a scratch worktree, alone and as the stack #134 + #135 + #136

**Verdict:** safe to merge after #134, with the small fix below (applied with the
merge). The doubled label is gone in every order email and every language the module
speaks. One case gives two names again: a shipping line renamed in billing's order
editor.

## Findings

### IMPROVEMENT - MEDIUM — a line renamed in billing's order editor is named twice, differently

The delivery line takes `"method_name"` from the shipping line whenever the key is
there. The order table takes the line's `"name"`. Billing's order editor (0.31) keeps a
line's stored keys and lets the name be changed, which is the only way to change the
delivery of a placed order. After such an edit the two disagree.

**Scenario:** an order is placed with "Post". The admin edits the order and renames the
shipping line "Shipping: Parcel locker". The paid and shipped emails then show
"Shipping: Parcel locker" in the table and "Delivery: Post — <address>" under it.
Confirmed with a test before the fix.

The comment above `method_name/2` says the line's own name wins, "so the table row and
the delivery line cannot give two names". That holds for a line stored before the key
and not for one stored with it.

**Fix (applied with the merge).** `"method_name"` is used only while the
line's name still contains it. A renamed line is named by its name with the label taken
off (`strip_shipping_label/2`), and never by the method the order was placed with: the
lookup of the current method stays reserved for a line stored before the key whose name
carries no label. One test covers a rename with the label and one without; the
engineering reference says the rule.

### NITPICK — the two PRs do not merge without a code conflict

The description says #134 and #135 conflict only in the gettext reference lines. They
also conflict in `build_order_line_items/1`: both rewrite the comment above
`"pay_on_delivery"`, and #134 adds the `"pickup"` key after it. The resolution keeps
both keys and #135's comment. Nothing to change in the PR; resolved that way in the
merge.

## What was checked

- **The label comes off in the language it was stored in.** `strip_shipping_label/2`
  makes the label again through `Shop.shipping_line_name/1`, the one place that makes
  it, in the order's `checkout_language`, the email's locale, then every known locale,
  and takes off a prefix and suffix only when both match and something is left between
  them. A method whose own name starts with "Shipping: " loses the label once. An
  unknown language falls back to the English message.
- **No query in the common case.** The current method is read only for a line stored
  before the key whose name carries no label, and `get_shipping_method/1` answers `nil`
  for a missing or malformed uuid.
- **An order with a saved profile has an address to show.** Billing snapshots the profile
  onto the order (`maybe_set_billing_snapshot/1`), so `address/1` does not read as empty
  for those orders and the description does not take the address's place.
- **The description is said once.** `description_is_destination?/2` decides both the
  delivery line and the table row. A carrier's `destination_label` wins over both, and
  the description then stays on the table row.
- **The pickup line across the two PRs.** Neither PR tests a converted pickup order's
  email: #135's tests build the line by hand, and #134's do not read the delivery line.
  A test added with the merge converts a cart with a pickup method and reads the shop's email:
  the method once, the description as the place, the buyer's address under "Address:".
- **The default templates all carry `{{delivery}}`**, the shipped email too, which has no
  table.
- **Translations.** No entry is untranslated or fuzzy in et, de, fr, ru and uk.

## For the release notes

- The delivery line starts with the bare method name. A stored `shop_order_*` template
  that wrote its own text around "Shipping: <method>" reads differently now.
- A stored template without `{{delivery}}` no longer shows the description of a pickup
  or of an order without an address, and `{{billing_address}}` is empty for a snapshot
  that holds only a country. Both are in the engineering reference.

## Deliberately not changed

- **A pay-on-delivery pickup.** `PriceDisplay.line_description/1` drops the "paid on
  delivery" note for a page that has an amount column, and the shipped email has none.
  The two flags together describe no real method.

## Gate

Run on 2026-12-19 against a private database, `PGPOOL=10`.

- **This PR merged onto `main` alone:** `mix compile --warnings-as-errors` clean;
  `mix test`: 6259 tests, 0 failures, 4 excluded.
- **The stack #134 + #135 + #136 with the review fixes:** `mix precommit` clean (compile,
  format, credo, dialyzer); `mix test`: 6370 tests, 0 failures, 4 excluded.
- The 4 excluded tests are `api/gate_test.exs` cases for a host with an older catalogue
  or none (`:old_catalogue`, `:no_catalogue`); the same 4 are excluded on `main`.
- The rename test fails without the fix (table "Shipping: Parcel locker", delivery line
  "Post") and passes with it.

Merging the stack needed the one code conflict of the nitpick resolved by hand, and the
`.po`/`.pot` files merged per message and extracted again
(`mix gettext.extract && mix gettext.merge priv/gettext --no-fuzzy`): 1726 messages per
language, none untranslated, none fuzzy. A line-based union of the three `.po` files
gives a file gettext cannot parse.

**Merged on 2026-12-20**, the three PRs in one merge commit on `main`, with the fix for
the finding above. On the merged `main`: `mix precommit` clean; `mix test`: 6370 tests, 0 failures, 4 excluded.
