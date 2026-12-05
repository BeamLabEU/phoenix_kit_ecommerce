# Review of the changes since 0.16.0 (release 0.17.0)

**Reviewed:** 2026-12-05 · **Range:** `0.16.0..001863e`

Scope: PR #128 (billing address offered as the delivery place, `02bfa1e` + review
`8bd019b`), PR #129 (`shop_warehouse_lines_by_options`, `bbab983`), the `mix docs`
warning fix (`042ba90`) and two lockfile upgrades (`d9f37ed`, `001863e`). Both PRs
already have Codex and Vibe reviews. This pass re-read the whole lib diff, with a
focus on the seams those per-PR reviews could miss: Warehouse's real
`LineOptions` contract, the dependency floors, and the lockfile upgrade that
landed after both reviews.

**Verdict:** ready to release as 0.17.0. No bug found. One small fix, one
defensive change and one doc correction were applied.

## Checked, fine

- **Shop option lines match Warehouse's `LineOptions` (local `main`, `370c8c3`).**
  `normalize/1` refuses more than 20 options, a key given twice after cleaning,
  non-text values and texts over 255 code points after its clean
  (tab/newline runs → space, `\p{Cc}` removed, trimmed).
  `WarehouseSourceKind.options/1` cleans the same way, clamps to 255 code points,
  dedupes by cleaned key, converts numbers and booleans to strings and caps at 20,
  so Warehouse never refuses a line the shop builds. Grouping uses Warehouse's own
  `line_key/1` (`{item_uuid, sorted {key, value}}`), so `{:duplicate_lines, _}`
  cannot arise from the shop's grouping. Invalid UTF-8 cannot reach `option_text/1`:
  order lines come from `jsonb`.
- **The write-off retry cannot loop and has no side effect to undo.** A refused
  `post_sale` writes nothing. The retry fires only for lines that carried
  `"options"`, and summed lines carry none. Shortage naming (`named/2`) maps by
  item, so several option lines of one item still name the item.
- **Dependency floors.** `Utils.Slug.slugify(_, transliterate: true)` predates core
  3.5.0 by far (core ≥ 3.x ignores the option, romanization is always on);
  `Settings.update_boolean_setting_with_module/3` and `get_setting_cached/2` are
  used elsewhere in the package already; the `BillingProfile` address fields
  exist in billing 0.25. No requirement needs raising.
- **The lockfile upgrade after the PR reviews** (`001863e`: billing 0.30.0,
  catalogue 0.51.0, entities 0.9.0, AI 0.32.0, locations 0.11.0, ecto 3.15) compiles
  with `--warnings-as-errors` and passes dialyzer and the full suite (below).
- **The cart marker does not leak.** `"shipping_destination_suggested"` is read
  only by `CartQuote` and the checkout. The order is built from named keys, not by
  copying cart metadata, and `drop_all/1` removes the marker with the destination.

## Fixed

- **NITPICK (fixed).** `DestinationSuggestion.clean/2` sliced before trimming,
  so leading blanks counted against the 64-character city cap and the 255-character
  field caps. It now trims, slices and trims again. Pinned in
  `destination_suggestion_test.exs` ("leading blanks do not count against the cap").
- **NITPICK (defensive, fixed).** `ShippingDestinationPicker.choose_suggested_locality/2`
  returned without `after_lookup/2` when the automatic store failed, unlike every
  other `:localities` answer. A coalesced request cannot be pending on that path
  today, because typing spends the suggestion and `suggested_answer?/1` then refuses.
  The call makes the path behave like the others if that ever changes.
- **Doc (fixed).** The engineering reference said the suggestion "fills the editor
  only while the cart holds no part of a place". In fact the address is also offered
  beside a stored city, as the picker's moduledoc says. The guide now says so.

## Deliberately not changed

- Warehouse `LineOptions` exists only on Warehouse `main`. The switch is guarded
  (`line_options_supported?/0`, disabled checkbox with a hint, refusal on enable),
  so releasing before Warehouse is fine. The Warehouse requirement (`~> 0.7`) stays.
- The shop does not send an option `"name"` (the option's display name), so
  Warehouse's `text/1` humanizes the key. The order line stores no option name to
  send. That would be a separate change.

## Validation

- `mix precommit` (compile `--warnings-as-errors`, format, `credo --strict`,
  dialyzer): clean.
- Full suite on a private, freshly created database
  (`PGHOST=postgres-test PGDATABASE=<private> PGPOOL=10 mix test`):
  **5,954 tests, 0 failures, 10 excluded**. The 10 are the
  `:warehouse_line_options` tests, which the locked Warehouse 0.7.0 cannot run.
- With `PHOENIX_KIT_WAREHOUSE_PATH=../phoenix_kit_warehouse` (`370c8c3`):
  `warehouse_lines_by_options_test.exs`, `order_stock_handler_test.exs`,
  `settings_stock_tracking_test.exs`, `warehouse_source_kind_test.exs`:
  **93 tests, 0 failures**, with the excluded tests now included. The lockfile was
  restored afterwards.
