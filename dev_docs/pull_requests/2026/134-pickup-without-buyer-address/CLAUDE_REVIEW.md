# PR #134 — Let a pickup shipping method skip the buyer's address at checkout

- **Author:** timujinne
- **State:** open at review time, head `fc2e47e`; #135 reads the `"pickup"` flag this PR
  writes onto the shipping line
- **Reviewer:** Claude, 2026-12-19, read as `3d5cefb...fc2e47e` and run merged onto
  `main` at `e1bd5b0` in a scratch worktree, alone and as the stack #134 + #135 + #136

**Verdict:** merge with the fix below. One bug: under
`shop_shipping_selection_position: "checkout"` a shopper who has chosen a delivered
method once can get back to the method list only by typing an address, which is what
the PR set out to stop. The fix and its tests are written and pass on the stack; they
are not on `main`, because the PR is not merged. The rest holds.

## Findings

### BUG - MEDIUM — after one click on a delivered method, the pickup is out of reach without an address

Under the "checkout" selection position the billing step comes before the method list.
The PR lets the address wait while a pickup is on offer, and `shipping_continue` sends a
shopper who chose a delivered method without an address back to billing
(`review_or_billing/1`). From there the page offers one way forward: "Continue to
Review". The form is strict now, because the cart has a delivered method, so that button
needs the address. Once the address is typed, `next_step_after_billing/1` goes to the
review (a method is selected), and only the review has "Change delivery details".

So the list of methods is reachable again only through a complete address. The cart page
is no way out either: under this position it renders no shipping section.

**Scenario:** a pickup and a courier are offered. The shopper fills in name and email,
continues, clicks the courier to look at it (the click stores the method on the cart),
and continues. They are sent back to billing with the address fields marked. They meant
to collect the order and have no address to give. Every path to the pickup now asks for
one: they type the shop's address or a made-up one, reach the review, go back to the
list, and choose the pickup. The same holds after "back" from the shipping step with the
courier selected, and for a cart that arrives with a delivered method already on it.

The PR's own test shows the path: "the billing form follows the method when the shopper
returns to it" fills in a complete address before it can return to the list.

**Fix (on the stack, applied with the merge).** While a delivered method is selected, a
pickup is on offer for the form's country, the position is "checkout" and skipping is
not `:always`, the billing step shows a "Change delivery details" button
(`#checkout-billing-change-shipping`, the `billing_to_shipping` event). The event checks
what the form asks for besides the address, as "Continue" would, and opens the method
list; the address is then settled by the method chosen there, through the PR's own
`review_or_billing/1`. The requirement and the offer are worked out together in
`billing_address_state/2`, under the same cache key as before. The label is an existing
message, so no translation is added.

Tests, in `checkout_pickup_step_test.exs`: the bounced shopper reaches the pickup and
places the order with no address on the snapshot; a blank email keeps them on billing;
the event from a page that does not offer it changes nothing; no button without a pickup
on offer; the button shows for a cart that arrives with a delivered method.

## What was checked

- **The server rule cannot be talked out of the address.** `validate_billing_completeness/2`
  reads the flag from the method of the locked cart (`pickup_shipping?/1`), never from
  `billing_data` or params. A loaded `shipping_method` is trusted only while its uuid is
  the cart's `shipping_method_uuid`; a deleted method reads as no pickup.
  `validate_shipping_method_available/1` still runs after it, so a pickup that is
  inactive or does not serve the country is refused as before.
- **A pickup still asks who is buying.** The `:identity` level (name, country, the phone
  under `shop_require_phone_at_checkout`) now applies to every shippable cart with a
  pickup, also when the payment option asks for no billing profile.
- **Only a fixed method is a pickup.** `pickup?/1` ignores the flag on a carrier-priced
  method, and the changeset drops it on write after the provider is put, so it does not
  come back ticked. The flag is stored as a real `true` only, through the same top-level
  param path as `pay_on_delivery` (`pop_flag/2`, `put_flag/3`), and the other metadata
  keys stay.
- **Blank fields left out of the snapshot break no reader.** Every reader of
  `billing_snapshot` in the shop uses `snapshot["key"]`, which reads a missing key as
  `nil`: the confirmation page, the account's order page, `OrderEmailDefaults`, the order
  export. The guest email is required before the snapshot is built.
- **The billing form follows the cart.** `put_cart/2` now rebuilds the form on every cart
  change. `billing_data` holds what was typed (merged on every change event), so a
  broadcast from another tab loses nothing; the cached requirement is keyed by the cart's
  uuid, `updated_at`, method and the form's country, so a keystroke costs no query.
- **A bounce reads the cart again.** `handle_order_result/2` drops the cached requirement
  and re-reads the cart, so a flag an admin cleared meanwhile makes the form strict.
- **The line's `"pickup"` key and billing's order edit.** The comment says billing keeps a
  line's stored keys from 0.31 on. That is so in the locked billing (0.31.0): its order
  form merges the stored line under the edited fields. The requirement is `~> 0.25`, so
  on an older billing an edited order loses the key; only #135's delivery line reads it,
  and it then falls back to the address.
- **The API fields.** `pickup` sits beside `pay_on_delivery` in the cart view, the
  shipping options and the order export; the export reads the order's own line, not the
  method as it is now.
- **Translations.** No entry is untranslated or fuzzy in et, de, fr, ru and uk.

## For the release notes

- A guest's billing snapshot no longer stores blank fields as `""`, for every guest
  order. A host that reads `billing_snapshot` with `Map.fetch!/2` or pattern matches on a
  key being present must treat a missing key as blank.
- `OrderEmailDefaults`: `{{billing_address}}` is empty for a snapshot that holds only a
  country (the same hunk is in #135).

## Deliberately not changed

- **The requirement is cached per cart, method and country.** An admin who flags or
  unflags a method is seen on the next cart change, as the description says. The server
  check is always current, and a bounce drops the cache.
- **`pickup_offered?/2` runs in `mount/3`** (once for the dead render, once connected)
  when no method is selected under the "checkout" position. The page already reads the
  cart, the payment options and the profiles there.

## Gate

Run on 2026-12-19 against a private database, `PGPOOL=10`.

- **This PR merged onto `main` alone:** `mix compile --warnings-as-errors` clean;
  `mix test`: 6285 tests, 1 failure, 4 excluded. The failure is not this PR's, see below.
- **The stack #134 + #135 + #136 with the review fixes:** `mix precommit` clean (compile,
  format, credo, dialyzer); `mix test`: 6370 tests, 0 failures, 4 excluded.
- The 4 excluded tests are `api/gate_test.exs` cases for a host with an older catalogue
  or none (`:old_catalogue`, `:no_catalogue`); the same 4 are excluded on `main`.

**The one failure is a test of #131 that races, on `main` too.** `ShippingEstimatesTest`,
"a row still queued when its quote comes into effect is not pending; the quote going
stale asks it afresh", asserted exactly one estimate call after the wave. The picker asks
its own quote for the stale one as well; when that answer is stored before the wave
fires, the row already has its price and the wave asks nothing (0 calls). Seen in 1 of 8
runs of the file on plain `main`, 1 of 3 with this PR, and 1 of 24 with the calls
printed. The test's last lines already allowed for either source of the price; the count
did not. Fixed on `main` with this review: at most one call. 20 of 20 runs pass, and
`mix precommit` is clean on `main` with it.

The fix for the finding above is not on `main`: it changes code only this PR has. It is
kept as commits on top of the three merges, for whoever merges the PRs.
