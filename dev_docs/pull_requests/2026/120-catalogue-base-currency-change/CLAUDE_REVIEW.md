# PR #120 — Base-currency change: reprice a catalogue-backed shop

**Author:** timujinne · **Merged:** 2026-11-20 (`9475b05`, follow-up `e290d39`, released in 0.13.0)
**Reviewed:** 2026-12-14 against `main` at `372c7b9` · **Reviewer:** Claude

A late pass over the catalogue leg of `reprice_for_base_change/3` as it is at
HEAD, after the Codex and Grok reviews and their follow-up. Findings already
in [CODEX_REVIEW.md](CODEX_REVIEW.md), [GROK_REVIEW.md](GROK_REVIEW.md) and
[FOLLOW_UP.md](FOLLOW_UP.md) are not repeated. One read-only reviewer read the
code and the resolved catalogue dependency; each finding below was checked
against the code before it was fixed.

**Verdict:** one bug and one improvement fixed, one limitation documented
(its fix belongs in billing), three nitpicks: two fixed, one removed as dead
code.

## BUG - MEDIUM — a catalogue category option with no `modifier_type` kept its old-currency surcharge (fixed)

`reprice_option_definitions/3` repriced only `%{"modifier_type" => "fixed",
"price_modifiers" => _}`. The storefront prices a definition with no
`modifier_type` as fixed (the fallback clause of
`Options.get_effective_modifier_info/3`; `Map.get(opt, "modifier_type",
"fixed")` in the price range and total). Legacy schemas never lack the key,
because `OptionTypes.validate_options/1` puts it in before they are stored.
A catalogue category's `option_schema` is stored as written:
`CategoryCommerce.changeset/2` validates it and throws the normalised list
away. The schema is written programmatically, by a host tool or a data
migration, which are exactly the writers likely to leave the key out.

**Scenario:** base USD → JPY at 150. Items and their own modifiers are
scaled, but a category's `"L" => "5"` surcharge stays 5, so a +5 USD option
now sells for +5 JPY. The returned count leaves it out, so nothing reports
it. The item pass already treated the same key as fixed (`Map.get(types,
key) || "fixed"`), so the item and category passes disagreed.

**Fix:** a definition counts as fixed when `Map.get(opt, "modifier_type",
"fixed") == "fixed"`, the storefront's default. Pinned in
`base_currency_reprice_catalogue_test.exs` ("a category option with no
modifier_type is repriced as the fixed surcharge the storefront charges"). The
test also checks that the stored schema really lacks the key and that the
storefront reads it as fixed. Storing the normalised list in `CategoryCommerce`
would also close it, but that changes what a host reads back. The reprice fix
works for rows already stored.

## IMPROVEMENT - MEDIUM — the run's refusals had no `Errors.message/1` clause (fixed)

AGENTS.md: a context error is an atom or a tagged tuple *with a clause in
`Errors.message/1`*. The PR added `:no_shop_catalogue` and
`{:search_rebuild_failed, _}`, but these reasons fell to the catch-all
`"Unexpected error: #{inspect(reason)}"`:

- `{:invalid_multiplier, _}`
- `{:catalogue_item_reprice_failed, uuid, reason}` and
  `{:catalogue_category_reprice_failed, uuid, reason}`
- the older `{:unknown_currency, _}`, `{:ambiguous_modifier_overrides, _}`,
  `{:global_options_reprice_failed, _}`, and `{:product_ | :category_options_
  | :shipping_method_reprice_failed, uuid, _}`

For a failed write, the catch-all inspected a tuple holding the
`%Ecto.Changeset{}`, whose changes are the item's whole `data` map. The
"never the changeset" comment in `errors.ex` exists to forbid exactly that.

**Fix:** a translated clause for each, in all six catalogues. A failed row is
named by uuid and its changeset is never inspected. The ambiguous-override
refusal is plural on the mismatch count. Pinned in `errors_test.exs`, which
also asserts that no message contains "Changeset".

## IMPROVEMENT - MEDIUM — through billing, the run is capped at the repo's default timeout (documented, not fixed here)

`atomically/1` runs inline when a transaction is already open.
`PhoenixKitBilling.change_base_currency/2` opens its transaction without a
`:timeout` and takes no option to pass one, and DBConnection's deadline covers
the whole transaction ("queued and checked out the connection for longer
than 15000ms"). Each catalogue item is several round trips: a category lock,
an item lock, a preload, the catalogue's own derive-and-update, and an
activity row. A few thousand items, a normal size after a Shopify sync, can
then never change base through billing, the supported path. Every attempt
raises and rolls back. A direct call runs with `timeout: :infinity`, but it
does not promote the new base.

**Not fixed here:** the fix is billing's, either a `:timeout` option on
`change_base_currency/2` that it forwards, or `timeout: :infinity` like the
direct path. The shop cannot lengthen a transaction it did not open.
`reprice_for_base_change/3`'s doc and the engineering reference now say that
a host with a large catalogue must raise its repo's `:timeout` until billing
does one of those. Batching the item writes would shorten the run but not
remove the cap, and it is not worth the lock-order work on its own.

## NITPICKS

- **The relayed write error could stay in the caller's process (fixed).**
  `reprice_one_catalogue_item/2` deleted `@item_write_failure_key` only on
  `{:error, _}`. A refusal that rolled nothing back inside the catalogue (an
  ambiguous override, `:malformed_ecommerce_data`) comes back as
  `{:ok, {:error, _}}` and left the key in, say, a LiveView process. It was
  harmless, because the next call deletes it first. The key is now taken on
  both branches.
- **The catalogue category write logged no diff (fixed).** The item writes
  pass `logged_data_paths: paths`, the category write passed none, so its
  `category.updated` entry did not show the option-schema change. It now
  passes `[["ecommerce", "option_schema"]]`.
- **A dead error clause (removed).** Nothing has produced
  `{:unsupported_product_source, _}` since the follow-up removed that refusal.
  The clause, its type entry, its test and its msgid are gone.

## Checked, fine

- **Lock order.** Catalogue advisory lock, then legacy rows, the options
  advisory lock, legacy categories, shipping, catalogue categories, then items
  (category `FOR SHARE`, then item `FOR UPDATE`). The catalogue's own save,
  create, trash and move paths take the advisory lock or the category before
  the item. No cycle.
- **Rollback.** A nested rollback inside `update_item`/`update_category`
  aborts the outer transaction, and the reason reaches `{:error, _}` through
  the relay. A rescued Oban insert error also rolls back.
- **Optional dependency.** Every catalogue reference sits behind
  `catalogue_loaded?/0`, with `no_warn_undefined` set.
- **Amounts.** Number, map and explicit-override modifier shapes are all
  handled. A multiplier of 1 leaves amounts and JSON types alone. Rounding is
  `Decimal` to the new currency's `decimal_places`. A multiplier that is NaN,
  infinite or ≤ 0 is refused.
- **Owned paths.** `ShopifyAttribution.changed_paths/2` with the catalogue's
  splice against the locked fresh row loses no sibling key.

Pre-existing and outside this PR: the legacy product pass still reads every
product without a lock (`repo().all(Product)`) and has no late pass, so a
concurrent legacy edit is overwritten and a product created during the run is
not repriced. The catalogue leg was hardened against exactly this. It is
noted here for a later change.

## Validation

`mix precommit` and the full `mix test` suite — see the commit.
