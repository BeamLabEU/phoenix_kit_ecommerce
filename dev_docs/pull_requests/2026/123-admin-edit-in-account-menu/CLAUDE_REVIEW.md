# PR #123 — Hand the admin Edit target to the host layout; in-page button behind a setting

**Author:** timujinne · **Merged:** 2026-11-24 (`bb979fe`, released in 0.15.0)
**Reviewed:** 2026-12-14 against `main` at `372c7b9` · **Reviewer:** Claude

The Vibe review covers the hand-off and the permission gate; this pass re-read
the merged code at HEAD with the settings-wrapper and audit-trail conventions
of AGENTS.md in mind.

**Verdict:** no bug. One improvement and one nitpick, both fixed.

## Checked, fine

- **The gate runs once, on the socket.** `maybe_assign_admin_edit/4` is the only
  writer of `:admin_edit_url`; the three storefront pages pass `{assigns}` to
  `ShopLayouts.shop_layout/1`, which forwards the two attrs to `app_layout`.
  The cart, checkout and confirmation pages assign no target and get the attrs'
  `nil` defaults.
- **No empty bar row.** The wrapper's `:if` is `@show_cart_bar or
  @show_edit_button`, and `@show_edit_button` already folds in the nil URL.
- **Toggle direction from a stale tab.** The handler flips the socket's value,
  not the stored one. On a second, stale admin tab the click writes the value
  opposite to the checkbox that admin sees, which is what they asked for.

## IMPROVEMENT - MEDIUM — the switch changed a storefront setting without an audit row (fixed)

`toggle_admin_edit_button` (and the cart-bar toggle it was copied from) wrote
the setting and flashed, but logged nothing. Its sibling,
`toggle_index_breadcrumbs` (#124), logs `shop.index_breadcrumbs_changed`.
AGENTS.md puts activity logging on the `{:ok, _}` branch of every successful
mutation, and a changed storefront switch is a mutation an operator may need to
trace ("who turned the Edit button on?").

**Fix:** both toggles now log, `shop.admin_edit_button_changed` and
`shop.cart_bar_changed`, with the new boolean in metadata and no PII. Neither
string is a notify action. Pinned in `settings_admin_edit_button_test.exs`
(the row is written, and none on the permission refusal) and in the new
`settings_cart_bar_test.exs`, which also gives the cart-bar toggle its first
test. The cart-bar toggle got an `id` so the test can target it.

## NITPICK — the setting was read in two places with the default written twice (fixed)

`shop_show_admin_edit_button` was read by a private function in `ShopCards`
(with a rescue) and another in `Web.Settings` (without one), each with its own
default. The two agreed, but AGENTS.md wants one reader per setting so the
admin UI and the storefront cannot disagree. `shop_show_cart_bar` had the same
pair.

**Fix:** `Web.Helpers.admin_edit_button_enabled?/0` and
`Web.Helpers.cart_bar_enabled?/0` sit beside `index_breadcrumbs_enabled?/0`,
and both callers use them. The admin Edit button turns on only for an explicit
`"true"` and counts a settings error as off. The cart bar now hides only for an
explicit `"false"`, and a settings error counts as on, which matches its
fail-toward-showing rescue. Before, an unrecognised stored value hid the cart
bar. The toggle writes only `"true"` and `"false"`, so stored values are
unaffected. Both readers are pinned against malformed values. The engineering
reference names both readers and both audit actions.

## Validation

`mix precommit` and the full `mix test` suite — see the commit.
