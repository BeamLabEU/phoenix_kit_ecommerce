# PR #129 — Keep product options on warehouse lines

**Author:** timujinne · **State:** merged 2026-12-01 (`bbab983`) · **Reviewed:** 2026-12-01

Adds the `shop_warehouse_lines_by_options` setting (default `false`, module `shop`):
off, Warehouse gets one summed line per catalogue item as before; on, one line per
item and chosen options, each carrying `"options"` (`[%{"key", "value", "label"}]`).
A Warehouse without `PhoenixKitWarehouse.LineOptions` (`line_key/1` + `text/1`) keeps
getting summed lines (logged once per node) and the switch refuses to turn on. A
write-off that Warehouse still refuses for its lines (`:invalid_lines`,
`{:duplicate_lines, _}`) is retried once with summed lines. The refund receipt mirrors
the posted lines, options included, whatever the setting says by then.

**Verdict:** merged. No bug found. The Codex review's two findings (inverted toggle
value, harness enabling the tests on module presence alone) were re-checked against
the code and are fixed.

## Checked, fine

- **Grouping uses Warehouse's own identity.** `WarehouseSourceKind.row/2` groups by
  `StockTracking.warehouse_line_key/1` (Warehouse's `LineOptions.line_key/1`), so the
  shop never sends what Warehouse refuses as a duplicate. Verified against the pinned
  Warehouse 0.7.0: `GoodsIssues.create_and_post/2` answers
  `{:error, {:duplicate_lines, item_uuids}}` when an item appears on more than one
  line, and `:invalid_lines` for malformed lines — the two reasons `line_refusal?/1`
  matches are real answers of the pinned version, not invented ones.
- **The retry terminates.** `retry_summed/4` fires only when the refused lines carried
  an `"options"` key; summed lines never carry one, so the second `write_off/4` call
  cannot loop. Insufficient stock is handled before the generic error branch and is
  never retried.
- **Option cleaning stays within Warehouse's limits and is deterministic:** control
  characters (NUL included, it is `\p{Cc}`) removed, tab/newline runs collapsed,
  trimmed, cut to 255 code points, keys deduped after cleaning (`"size"`, `" size "`,
  `"si\u0000ze"` are one option — pinned), sorted by key, capped at 20. A list value is
  one choice whatever order it was stored in. An unkeyed line (labels only, no
  `"selected_spec_keys"`) is identified by its labels, matching the `SelectedSpecs`
  contract; a keyed line carries value key as `"value"` and the buyer's label as
  `"label"`.
- **Reads fail closed.** `lines_by_options?/0` rescues and catches (a raising or
  exiting settings module reads as off — pinned); `split_lines_by_options?/0` also
  requires `line_options_supported?/0`, which demands BOTH `line_key/1` and `text/1`
  (the `LineKeyOnly` fake pins that half is not enough). The "unsupported" warning is
  logged once per node via `:persistent_term`.
- **The setting write is idempotent at the UI and the DB.** The checkbox submits the
  intended value (`phx-value-enabled={to_string(not @lines_by_options)}`), not a
  toggle of the current one, so two admins clicking an unchecked box leave it on
  (pinned by a two-session LiveView test); core's `update_setting_with_module/3`
  emits no UPDATE when value and module are unchanged.
- **Enabling requires a supporting Warehouse; disabling always works.**
  `set_lines_by_options(true)` answers `{:error, :warehouse_without_line_options}`
  otherwise (message clause pinned in `errors_test.exs`, translated in all six
  locales), and the settings page disables the checkbox with an explanatory hint in
  that case — and leaves it enabled when the setting is on, so it can be turned off
  after a Warehouse downgrade (pinned).
- **Admin wiring follows the house pattern:** `Authz.authorize(socket, :manage_settings, …)`
  wrapping a `gated_event` clause; `manage_catalog` does not unlock the switch
  (pinned in `authz_test.exs`); the activity log `shop.warehouse_lines_by_options_changed`
  is written only on `{:ok, _}` with the actor from `Web.Actor`.
- **Stock, shortage and the low-stock reminder stay per item.** `crossed_minimum/1`
  now sums `issued_quantity` per item across its (possibly several) lines and uniq's
  the items for the stock read; `after_posting/2` broadcasts each item once. The
  refund notice names the combination via `StockTracking.line_name/1` (name + options
  text, options alone when there is no name).
- **Refund receipt mirrors the sale's lines.** `post_return/3` takes
  `["item_uuid", "name", "options"]` from the posted issue, so the receipt is right
  whatever the setting says at refund time (pinned: turn the setting off between paid
  and refunded).
- **Test harness.** `:warehouse_line_options` is excluded through the production
  capability check (`StockTracking.line_options_supported?/0`), not module presence.
  The fake `LineOptions` mirrors the real module's answers and a tagged test compares
  them line by line in builds whose Warehouse has the module. With the locked
  Warehouse 0.7.0 (no `LineOptions`) the tagged describes exclude and the
  refusal-fallback describe runs against the fake — confirmed by the excluded count.
- **gettext:** new msgids are in `default.pot` and all six locales, zero `#, fuzzy`
  entries; the ~820 changed lines per catalogue are reference line numbers shifted by
  the growth of `web/settings.ex`, not translation churn.

## Deliberately not changed

- `@max_options`/`@max_option_length` are the shop's own constants, commented as
  Warehouse's limits. A newer Warehouse with different limits would make the shop's
  caps stricter than needed — the safe direction — and the pinned 0.7.0 exposes no
  limit API to read, so hardcoding stays.
- The activity log records a change entry even when the stored value did not change
  (two admins clicking): the click is the audited action. Accepted.

## Validation

- `mix compile --warnings-as-errors`, `mix format --check-formatted`,
  `mix credo --strict`, `mix dialyzer` — clean (locked deps: core 3.10.0, billing,
  catalogue/entities, Warehouse 0.7.0 — no `LineOptions`, so `:warehouse_line_options`
  excludes, 10 exclusions in the full run).
- Focused: `warehouse_lines_by_options_test.exs`, `warehouse_source_kind_test.exs`,
  `order_stock_handler_test.exs`, `errors_test.exs`, `settings_stock_tracking_test.exs`,
  `authz_test.exs`, `shipping_picker_test.exs`, `destination_suggestion_test.exs`,
  `shipments_tracking_test.exs`, `shipments_test.exs` — all green.
- Full suite: `PGPOOL=8 mix test --max-cases 6` on a freshly reset test database —
  green (see the PR #128 review for the run notes; the same run covers both PRs).
