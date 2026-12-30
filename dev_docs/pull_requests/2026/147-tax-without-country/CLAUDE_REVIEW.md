# PR #147: Fix checkout placing a taxable order with no tax when the buyer has no country

- **Author:** timujinne
- **State at review:** open, draft, head `38355359`
- **Reviewer:** Claude (Opus 5.6), 2026-12-30
- **Verdict:** no bugs found; ready to merge once the author takes it out of draft.

## What was checked

- **Review and order use one country rule.** `preview_checkout_totals/2` and the
  conversion both resolve buyer, cart, then (nothing to ship) the shop's settings.
- **The unwritten preview is complete.** `price_without_writing/2` changes tax and
  total only. It runs only for a cart that ships nothing, where the country moves
  no other figure.
- **The refusal comes before anything is written.** `require_tax_country/3` runs
  before the user, profile and country steps, inside the conversion transaction.
- **It judges the lines, not the stored subtotal**, so a stale zero does not let a
  taxable cart through.
- **Another buyer's profile leaks nothing.** An unknown or foreign profile still
  gets the owner check's error, not "country missing".
- **Every way into review asks.** Mount, billing step, payment step, shipping step,
  a cart changed in another tab, and confirm. The question opens the billing step,
  so it cannot loop on review.
- **A cart that ships never takes the shop's country**, so the shop's settings
  cannot choose the buyer's delivery methods.
- **Translations.** Both strings are filled in de, et, fr, ru and uk; no fuzzy
  entries.

## Findings

### NITPICK: the buyer may have to fill in more than the country

The question reuses the full billing form, so a saved profile that also lacks a
name must have it completed, though only the country is needed for tax. This is how
every other incomplete profile is handled; not worth a separate form.

### NITPICK: gettext line references are not refreshed

The catalogues were edited by hand, as the PR says. References only; run
`mix gettext.extract --merge --no-fuzzy` on `main` after the merge.

## Upgrade note for the release

These belong in the CHANGELOG entry:

- With tax on, code that calls `convert_cart_to_order/2` without a country now gets
  `{:error, {:billing_incomplete, ["country"]}}` when the shop's settings name none,
  and a taxed order when they do. It used to get an untaxed order.
- `shop_default_tax_country` no longer applies to a cart that ships.

## Validation

See the review of #146: both PRs were validated together.

## Second look (2026-12-30), head `058fdbf6`

- **State:** open, no longer a draft. Two commits since the first look.
- **Verdict:** ready to merge; one small fix to apply with the merge.

### What changed

- `ff644f03`: the billing completeness check counts a country that is not two Latin
  letters (`E1`) as missing, for a saved profile and for typed details. It is the
  rule `get_shipping_country/2` already read the country by, so an order can no
  longer pass the address check with a country nothing else can read.
- `058fdbf6`: the setting's help says that only an order with nothing to ship takes
  the shop's country. Correct, and translated in de, et, fr, ru and uk.

### NITPICK: the form does not mark an unreadable country

The context now refuses `E1`, but the form's `keep_blank_country/2` still looks for
a blank value only. The buyer is sent back to billing with "complete the billing
address" while the country, shown as "Select country...", carries no error. Only
old or directly written data can hold such a code. Not in the PR; confirmed by
adding `assert has_element?(view, @country_error)` to the test "is not placed by the
page, which takes the country chosen": it fails at `058fdbf6` and passes with

```elixir
# checkout_page.ex, keep_blank_country/2
if is_nil(ShippingCodec.country(country)) do
```

To be applied on `main` once the PR is merged.

### Validation

Merged onto `main` at `f79f054c`, which has #146 (no conflicts), without the fix:

- `mix precommit`: passed.
- Full suite in four partitions, each on a fresh database: 6746 tests, 0 failures,
  4 excluded.

With the fix: the checkout page test files, 297 tests, 0 failures; format and credo
clean on the two files.

Not checked: a browser, a real payment provider.

### After the merge (2026-12-30)

Merged into `main`; the country marker fix with its test assertion applied there, and
the gettext line references refreshed (references only). On the result:

- `mix precommit`: passed.
- Full suite in six partitions: 6746 tests, 4 excluded, 1 failure, not from this PR.
  `shopify_sync_scope_test.exs` waits 100 ms for its async check
  (`check_and_await/2`), which is too short on a loaded machine. That partition
  passed on two reruns, once with the same seed, and the file passed three times
  run alone.
