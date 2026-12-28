# 0.21.0 release review

- **Reviewer:** Claude (Opus 5.6), 2026-12-28
- **Range:** `0.20.0..265e9c9` (PR #141, its review fix, translations), plus the fixes below
- **Method:** one reviewer read the whole `lib/` diff again, against billing 0.32.0, which was
  published after PR #141 was written and is the first release with `hosted_checkout?/1`.
- **Verdict:** ready for the second review. Not published, not tagged.

## Findings

### BUG - MEDIUM — an option that does not take the cart's currency was still offered (fixed)

PR #141 asks billing whether a provider has a hosted checkout. Billing 0.32.0 has a second
rule, `Providers.supports_currency?/2`: EveryPay takes one currency when
`billing_everypay_account_currency` is set.

**Scenario:** that setting is EUR and the cart is in USD. EveryPay was offered, the order was
placed, and `start_order_payment/2` answered `:currency_not_supported` on every "Pay now".

**Fix:** `OnlinePayment.checkout_supported?/2` and `none_supported?/2` take the currency, so the
option is left out wherever a PayPal one is: the list, the cart, the conversion, the order pages.

### BUG - MEDIUM — a payment under review was answered with "please try again" (fixed)

Billing 0.32.0 answers `:payment_under_review` while it holds an earlier payment for an admin.
The order page showed "We could not start the payment. Please try again." beside "Pay now".
Billing refuses the second payment itself, so no money was at risk, but the advice was wrong.

**Fix:** a message of its own, and "Pay now" goes away until the page is reloaded.
`:currency_not_supported` now reads "Please contact the shop".

### NITPICK — an order whose online option was made an offline one (fixed)

Its option exists and is "supported", so the page kept a "Pay now" that billing refuses
(`:order_not_payable`). `order_checkout_supported?/1` now treats it like a deleted option.

### NITPICK — documentation (fixed)

The README named PayPal as an example of paying on the provider's page. The comment on
`validate_payment_option/1` described the billing-profile rule, which another function checks.

## Dependencies

The lock moves to billing 0.32.0, AI 0.34.0, entities 0.11.0 and mint 1.12.2. Requirements are
unchanged: both new billing functions are looked up at runtime. With billing 0.32.0 a guest
order is given to its account through billing's `assign_order_user/3`, the first Hex release to
have it, and no longer through the shop's own fallback.

## Left open, for the second reviewer

- **A shop with PayPal as its only option takes no paid orders once billing is 0.32.0.** That is
  PR #141's intent and the first upgrade note. The admin gets no warning in the shop settings.
- **Orders placed without the link to their option** (the bug `20ba602` fixed) are not repaired.
  Their metadata holds `payment_option_uuid`, so a backfill is possible.
- **The two-tab window:** an option dropped between the check at "Confirm order" and the cart
  lock still gives an order with no payment method. Milliseconds; see the PR #141 review.
- The named-schema half of `20ba602` has no test: the prefix is fixed at compile time.
- Not checked in a browser or with a live provider.

## Runs

- Full suite on the updated lock, with the fixes: 6569 tests, 0 failures, 4 excluded.
- After it `OnlinePayment.start/3` was split in two for credo, with no change of behaviour: the
  checkout, payment and order tests were run again (542 tests, 0 failures).
- `mix precommit`, dialyzer included, passes; `mix gettext.extract --check-up-to-date` is clean and
  no locale has an untranslated string.
- An older billing is covered by the tests that swap the providers module, not by a run against
  billing 0.31.0.
