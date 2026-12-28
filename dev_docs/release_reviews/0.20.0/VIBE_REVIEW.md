# 0.20.0 release review — second review

- **Reviewer:** Mistral Vibe, 2026-12-28
- **Range:** `0.19.0..1e5a15e` plus the first reviewer's fix commit `f9ec085`, reviewed as the
  prepared release (version already bumped to 0.20.0, not published, not tagged).
- **Method:** independent second pass. Re-ran the whole gate on a private database
  (`phoenix_kit_ecommerce_vibe_review`); verified the first reviewer's fixes and every
  CHANGELOG claim against the code; three focused read-only passes (fallback-removal
  completeness, import slot-key derivation, CHANGELOG/upgrade-notes cross-check); own read of
  the import key derivation, which is where the one new bug was.
- **Verdict:** one BUG found in the prepared code and fixed (below), two nitpicks fixed, the
  rest verified clean. Ready to publish from this review's side. Not published, not tagged.

## Findings

### BUG - MEDIUM — an option's price modifiers could attach to the wrong option (fixed)

The first reviewer's fix gave the mapping step and the importer the same key rule
(`ProductTransformer.option_keys/1`), but they call it on **different lists**: the mapping step
over the file's option names sorted by name (`CSVAnalyzer`), the importer over the product's
options in column order (`OptionBuilder`). For names that romanize to nothing (CJK — verified:
no CJK entries in `locale_slug`'s tables; Cyrillic romanizes fine and is unaffected),
`option_keys/1` falls back to **positional** keys, so whenever the two orders differ the same
option got different keys from the two derivations.

`_option_values` healed itself (the slot-keyed values are merged over), but `_price_modifiers`
stayed on the importer-side keys — while the product's option keys **are** the slot keys
(`Options.resolve_slot_to_option/1`). Result: modifiers orphaned, or read by the other option.
Reproduced before the fix: the color option's slot key held the size option's modifiers
(`["大", "小"]` under the color slot) — silent wrong pricing. Introduced by this release's own
fix work: 0.19.0 used one per-name rule on both sides (always agreeing); `a22e745` switched the
importer to `option_keys/1`, `f9ec085` the mapping step.

**Fix:** `build_metadata_extended/1` now keys both maps by the mapping's slot key when a slot
exists for the option's position (slots always carry `position` from their single producer),
and by the derived key otherwise — no orphaned keys. Regression test in
`imports_slot_keys_test.exs` pins the divergence precondition and the attribution; it fails
without the fix with the cross-wired evidence above. CHANGELOG bullet extended to match.

### NITPICK — stale "newest API" comment (fixed)

`test/core_pin_conformance_test.exs` still named `Languages.display_name/2` (3.12) as the
newest API called, contradicting `mix.exs` (3.14: `Auth.email_proven?/2`,
`PhoenixKit.SignInOptions`) — the same claim the first review fixed in `mix.exs`. Updated.

### BUG - MEDIUM — same collapse class on the Shopify API sync path (pre-existing, not fixed)

`Catalogue.SetSlug.normalise/1` ASCII-strips, so two non-Latin option names both slug to `""`
on the Shopify **API sync** path (`Shopify.VariantMapper` → `Catalogue.Writer`): one attribute
set, modifiers overwritten, silent merge. **Not in this release's diff** (last touched before
0.19.0) and not covered by the CHANGELOG claim, which is scoped to CSV import. Changing the
slug rule alters stored entity names (`catalogue_set_<slug>`), so it is a migration decision —
schedule it separately rather than slipping it into 0.20.0.

### BUG - LOW — duplicate names or duplicate slot keys still collapse silently (pre-existing, noted)

- The same option name twice in one product: `OptionBuilder` binds the mapping to the first
  match; the second option's values are orphaned. Malformed-input edge.
- `slot_key` is free-text editable in the mapping step and `ImportConfig` validates non-empty
  but not uniqueness across mappings: an admin-edited duplicate collapses last-wins. Recommend
  a uniqueness validation; a behavior change, maintainer's call.

### IMPROVEMENT — admin auto-key still ASCII-strips (pre-existing, noted)

`web/options_settings.ex` and `web/category_form.ex` derive option/category keys with the old
strip rule: a non-Latin label yields key `""` and the save fails **loudly** (key-format
validation), so no data corruption — but the auto-key UX is broken for non-Latin labels. Could
reuse the romanizing rule. Also `import/prom_ua_format.ex`'s category slug keeps only
`[a-zа-яёіїєґ0-9\s-]`; out-of-set group names collapse onto one category.

### NITPICK — CHANGELOG phrasing vs code (noted, no change)

- "Writes to a cart that is not active": the code also accepts status `"converting"` in the
  payment and most shipping paths; `quote_cart_shipping/2` and `lock_active_cart!/1` require
  exactly `"active"`. Documented in code comments.
- `Notifications.order_recipients/0` also includes `"*"` superadmins and Owner-role holders;
  the CHANGELOG names only the two permission keys.
- `API.ListOrders` filters `draft` but not `trashed_at` (and `API.GetOrders`/`OrderRefs` have
  no status filter). These are key-authenticated server sync tools, not buyer pages, so the
  CHANGELOG claim ("not shown to the buyer") holds — confirm the feed's intent anyway.

### Checked and rejected

- `CheckoutSignIn`'s `attr :current_locale` looks unread in the template but is load-bearing:
  `Helpers.page_path/2` reads `assigns[:current_locale]` to build the locale-prefixed links.
- `CoreEmailProof` surviving as a module is intentional (thin direct-call wrapper, actively
  used); `payment_option_column_available?/0` checks the host's migrated DB version, not the
  core version; the remaining `apply(Billing, …)` belongs to the kept `assign_order_user/3`
  guard.

## Verified clean (first reviewer's items)

- **Fallback removal (`f9ec085`):** no reference anywhere in `lib/`, `test/`, `config/`,
  gettext, dialyzer ignores or current docs to `CoreEmailProof.available?/0`,
  `reset_available?/0`, `:core_email_proof`, `:core_credential_reset`,
  `CheckoutSignIn.available?/0`/`any?/1`; only historical review docs mention the old keys.
  The `:needs_email_proof` tag is gone from `test_helper.exs` and all test files. Gettext
  catalogs: identical 1742-msgid sets in all 7 files, zero orphans. Dialyzer: 9 errors, all 9
  skipped, **0 unnecessary skips** (every remaining ignore still matches a real warning). The
  weaker rule ("no proof record → give the order to any confirmed account") is gone; the attach
  path strictly requires `CoreEmailProof.proven_at/1`.
- **Slot-key fix (`f9ec085`):** the old `normalize_slot_key/1` copy is gone; the wizard takes
  keys from `ProductTransformer.option_keys/1`; the execution path consumes the saved mapping's
  `slot_key` and never re-derives, so the proposal step is the right and only place. Latin keys
  unchanged, pinned by test.
- **Core pin 3.14.1:** consistent in `mix.exs` (compound form), `core_pin_conformance_test.exs`
  (must-admit/must-reject lists), README, CHANGELOG upgrading notes and `mix.lock`
  (phoenix_kit 3.14.1). Lock line in the CHANGELOG matches all six locked versions.
- **CHANGELOG cross-check:** all ten behavioral claims match the code (outcomes of
  `guest_account_outcome/3`, `:cart_not_active` + its `Errors.message/1` clause, the
  100-page/2,400-product cap, digital inputs removed with stored values kept, draft+trashed
  hidden from the buyer, order recipients, prune opt-in default off, attach default on, the
  four left-open items accurately described, the lock line).
- **Order email with unknown outcome:** marked as sent, logged as an error, not retried —
  matches the CHANGELOG, the moduledoc and the code comment; a deliberate at-most-once
  tradeoff, honestly documented.
- **`CheckoutSignIn` nil-safety after the guard removal:** core's `SignInOptions.any?/1` has no
  nil clause, but `is_guest` is mount-constant in `checkout_page.ex` and the component renders
  only for a guest, so `options` is always a struct there; `for_page/2` never returns nil.

## Left open (from the first review) — second assessment

- **Price-on-request lines in open carts:** accurately in the upgrade notes; no code rewrites
  stored lines. OK.
- **Order email with unknown outcome not retried:** deliberate, documented. OK as a known
  limitation.
- **`shop_attach_guest_orders` default on / changed `"always"`:** in the upgrade notes;
  whether the default should be opt-in remains the maintainer's call.
- **Settings-reset ids not browser-checked:** still needs a human pass. The mechanism
  (`toggle_failed/2` + `rev_id/4`, `web/settings.ex:3552-3562`) renames the DOM id after a
  failed save; the new-in-0.20.0 switches to click first: `toggle-shop-api-cart-prune`,
  `toggle-shop-attach-guest-orders`, the `shop-guest-account-mode-*` radios.

## Validation

- Baseline (prepared release, private DB): `mix precommit` exit 0 (compile
  `--warnings-as-errors` clean, `hex.audit` clean, format check OK, credo --strict 0 issues,
  dialyzer 9 skipped / 0 unnecessary). Full suite: **6521 tests, 0 failures, 6 excluded** —
  identical to the first reviewer's run.
- With this review's fixes: focused files green; the new regression test proven to fail
  without the fix (cross-wired modifiers) and pass with it; full suite **6522 tests, 0
  failures, 6 excluded**; `mix precommit` exit 0 again; `mix format --check-formatted` OK.
- Not checked in a browser (settings-reset ids, above); no publish, tag or release performed.
