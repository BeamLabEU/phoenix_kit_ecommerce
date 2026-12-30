# PR #146: Warn the shop owner when checkout cannot use a payment method

- **Author:** mdon
- **State at review:** open, head `d49afde7`
- **Reviewer:** Claude (Opus 5.6), 2026-12-30
- **Verdict:** mergeable with one fix, tested but not applied: it is in code that
  exists only on the PR branch.

## What was checked

- **The dashboard asks what checkout asks.** `unusable_online_options/2` and
  `none_supported?/2` both go through `checkout_supported?/2`, the filter the
  payment step uses.
- **A shop with no payment options gets no alert**, which is right: checkout
  places orders there without one.
- **The link exists.** `/admin/settings/billing/providers` is billing's own page.
- **After a refused order the notice replaces the flash.** `reselect_payment/1`
  remounts checkout, which shows "Payment is not possible right now".
- **Translations.** Every new string is filled in de, et, fr, ru and uk; no fuzzy
  entries.

## Findings

### BUG - MEDIUM: the payment step asks to select a method when none is left

Reproduced. The last usable method goes off while the buyer is on the payment
step, and they press Continue. The page shows the notice, and beside it the flash
"Please select a payment method" over an empty list.

`payment_choice_refused/2` calls `show_payment_choice/2`, which always sets that
flash. Before this PR the message put next replaced it. `put_unavailable_flash/2`
with `nil` now leaves it standing, so there are still two messages, and the second
is one the buyer cannot act on. The PR's test refutes only the old wording.

Fix:

```elixir
defp put_unavailable_flash(socket, nil), do: clear_flash(socket, :error)
```

and in "continuing with the last one says that nothing is left"
(`checkout_unavailable_provider_test.exs`):

```elixir
refute html =~ "Please select a payment method"
```

The assertion fails on the PR and passes with the fix.

### NITPICK: the warning is read once, at mount

The dashboard refreshes its counts every 30 seconds but not the warning, so an
open dashboard keeps it until a reload. Not worth a change.

### NITPICK: only the base currency is checked

A shop that sells in several currencies is not told about a method that takes the
base currency and refuses another. The text names the currency, so it is not wrong.

## Validation

#146 and #147 merged together onto `main` at `3db5e6db` (no conflicts), with the
fix above:

- `mix precommit`: passed.
- Full suite in three partitions, each on a fresh database: 6743 tests,
  0 failures, 4 excluded.
- Not checked: a browser, a real payment provider.

## After the merge (2026-12-30)

Merged into `main`, and the fix with its test assertion applied there. Checked
again on `main` without #147: `mix precommit` passed; full suite 6694 tests,
0 failures, 4 excluded.
