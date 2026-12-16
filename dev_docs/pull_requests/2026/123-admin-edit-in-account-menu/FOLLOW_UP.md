# PR #123 follow-up

## Claude review (2026-12-14)

- **IMPROVEMENT - MEDIUM** — The admin Edit button and cart bar toggles log `shop.admin_edit_button_changed` and `shop.cart_bar_changed`. Pinned in the two settings tests, including no row on a permission refusal.
- **NITPICK** — Both settings are read through `Web.Helpers.admin_edit_button_enabled?/0` and `Web.Helpers.cart_bar_enabled?/0`, from the storefront and the Settings page alike. Both readers are pinned against malformed stored values.
