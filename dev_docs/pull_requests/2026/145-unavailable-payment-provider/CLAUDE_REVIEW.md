# PR #145: Stop offering a switched-off payment provider and warn about it from the cart

- **Author:** timujinne
- **State at review:** open, head `2eb3e597`
- **Reviewer:** Claude (Opus 5.6), 2026-12-29
- **Verdict:** ready to merge. One improvement, to be made on `main` after the
  merge; one nitpick on record.

## What was checked

- **The shop's rule matches billing's.** `OrderPayment.known_provider/1` refuses a
  provider that is not in `all_providers/0`, not `provider_enabled?/1` or without a
  hosted checkout. `checkout_supported?/2` asks the same three, so the shop hides
  what billing would refuse.
- **The check is cheap.** `available?/0` of the four providers reads settings and
  calls no provider.
- **An unknown name creates no atom and does not raise.** It is looked up among
  billing's names as strings before `supports_currency?/2`, which uses
  `String.to_existing_atom/1`.
- **Placed orders keep "Pay now".** `order_checkout_supported?/1` leaves out the
  switched-off check on purpose; `awaiting?/1` and the notifications are unchanged.
- **A free order is not stranded.** A cart holding an option that went off is
  refused once, checkout forgets the option, and the order is then placed.
- **`require_payment_option` is opt-in.** The checkout page is the only caller that
  passes it, in both branches of `convert_opts/3`.
- **The late payment step keeps the shipping rules.** It replaces the review only
  when the page is still on it, and leaving it goes through
  `advance_after_billing/1`.

## Findings

### IMPROVEMENT - MEDIUM: a provider switched off while the buyer is on the payment step

Reproduced. The page answers "Failed to set payment option" and keeps the dead
option listed and checked. When no option is left, the "payment is not possible"
notice does not appear either, so Continue fails the same way until a reload. No
wrong order can result: conversion refuses. The PR names the listing part as left
for later. Fix: read the options afresh on that refusal and say which case it is.

### NITPICK: the active options are read more often

`assign_payment_blocked/1` runs one small query for every cart assign, also for a
cart with nothing to pay, and conversion reads the list twice. Not changed: the
table has a handful of rows, and a cached list would miss the change this PR is
about.

## Upgrade note for the release

A shop whose only payment option is online with an unconfigured provider cannot
check out until that is fixed. This belongs in the CHANGELOG entry.

## Validation

#144 and #145 merged together onto `main` at `6ccb5869`:

- `mix precommit`: passed (dialyzer has no errors outside the ignore file).
- Full suite on a fresh database: 6688 tests, 0 failures, 4 excluded
  (`old_catalogue`, `no_catalogue`, `analytics`).
- `mix gettext.extract --check-up-to-date`: failed on line references only (see
  the review of #144).

Not checked: a browser, a real payment provider.

## Resolution (2026-12-29, on `main` after the merge)

- **The payment step:** fixed in `CheckoutPage.payment_choice_refused/2`. A refused
  option leaves the list, the message asks for another only when there is a choice,
  and the notice shows when nothing is left. Two tests cover it in
  `checkout_unavailable_provider_test.exs`.
- **Gettext references (#144):** refreshed; no string changed.
- `mix precommit` and `mix gettext.extract --check-up-to-date` pass. Full suite, in
  four partitions on fresh databases: 6690 tests, 0 failures, 4 excluded.
