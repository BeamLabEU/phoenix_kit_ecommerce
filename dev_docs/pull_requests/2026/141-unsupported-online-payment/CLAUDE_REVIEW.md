# PR #141 — Do not offer an online payment option billing cannot take

- **Author:** timujinne
- **State:** open at review time, head `486dcf8`; merged on 2026-12-28
- **Reviewer:** Claude, 2026-12-28, read as `main...486dcf8` and run merged onto `main`
  at `e0e6ca5` in a scratch worktree

**Verdict:** safe to merge as it is. No defect was found in the PR's own code. One older
bug that the PR makes more visible is fixed on `main` separately (below).

## Findings

### BUG - MEDIUM (older than the PR) — an online order can lose the link to its payment option

`maybe_put_payment_option/2` writes `payment_option_uuid` on the order only when
`payment_option_column_available?/0` says core has reached V162. That check had two faults:

- it called `migrated_version_runtime([])`, which reads the `public` schema. On an install
  in a named schema the answer is 0, so the link was never written;
- it cached a "no" until restart. Core also answers 0 when it could not ask the database,
  so one bad moment affected every later order.

Billing refuses to take a payment for an order with no option (`:order_not_payable`), so
the buyer could not pay. Before this PR they got a "Pay now" that failed; with it,
`order_checkout_supported?/1` shows "contact the shop" for a provider that works.

**Fix, on `main`:** the check asks about the schema of billing's `Order`, and only a "yes"
is cached. The test in `checkout_online_payment_test.exs` covers the cached "no" and fails
without the fix. The named-schema half has no test: the prefix is fixed at compile time.
Orders already placed without the link are not repaired.

### NITPICK — `priv/gettext/default.pot` is out of date

`mix gettext.extract --check-up-to-date` fails on the merged tree. Every new string is
present and translated in all locales; the PR's reviewer traced it to a line reference.
Regenerated after the merge.

### IMPROVEMENT - MEDIUM — billing 0.32.0's new refusals read as "try again" (fixed later)

**Fixed for 0.21.0** with the lock raised to billing 0.32.0; see
`dev_docs/release_reviews/0.21.0/CLAUDE_REVIEW.md`.

`OnlinePayment.start/3` maps `:payment_under_review` and `:currency_not_supported` to
`:payment_start_failed`, "We could not start the payment. Please try again.". For a payment
under review that is the wrong advice. The author lists it as not covered. It belongs with
raising the locked billing to 0.32.0.

### NITPICK — a short window between the two-tab check and the cart lock (not fixed)

`shown_payment_option_dropped?/1` reads the cart before `convert_cart_to_order/2` locks it.
An option dropped in between still gives an order with no payment method. Closing it means
passing the shown option into the conversion; not worth it for milliseconds.

## Checked and found right

- A cart is judged after repricing, on the total the order will carry.
- A pre-checked option is always written to the cart before review, so the new refusal at
  "Confirm Order" does not hit an ordinary buyer. After it, checkout remounts and the
  options are loaded again.
- `:payment_selected` with no option keeps the shown one, and the confirm check covers the
  case where that one is stale.
- `hosted_checkout?/1` in billing 0.32.0 takes a string and answers true for a name it does
  not know; billing's own `start_order_payment/2` applies the same rule.
- `awaiting?/1` and `required?/1` answer as before the refactoring.

## Runs

- PR merged with `main`, locked billing 0.31.0: full suite, 6557 tests, 0 failures,
  6 excluded. Compile with warnings as errors, format and `credo --strict` are clean.
- PR merged with `main`, local billing 0.32.0: web, order and payment tests, 1867 tests,
  0 failures, 1 excluded.
- After the merge, on `main`: full suite, 6558 tests, 0 failures, 6 excluded; `mix precommit`,
  dialyzer included, passes.
- Not checked in a browser or with a live provider.
