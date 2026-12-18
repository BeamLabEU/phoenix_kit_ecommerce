# PR #133 — Add a comparison list of shipping methods: groups by delivery type, sort, Cheapest badge

- **Author:** timujinne
- **State:** open at review time, head `d9f892e`; top of the stack over #131 and #132
- **Reviewer:** Claude, 2026-12-16, read as `b195264...d9f892e` and run merged onto
  `main` at `c0bbdf0` in a scratch worktree

**Verdict:** safe to merge after #131 and #132. No bug found in what can be checked
without a browser. What the description leaves unseen in a browser is still unseen:
this review ran no browser either.

## What was checked

- **Every listed method has a row and a price cell.** On both pages the comparison,
  the presented prices and the estimates are built in one function from one list of
  methods, and every way into the checkout's shipping step goes through
  `assign_shipping_step/1`. A step that lists nothing gets an empty comparison, not a
  stale one.
- **One definition of the price.** `price_state/2` replaces the `cond` of
  `method_price/1` clause for clause, and the sort, the badge and the "from" price read
  it through `row_price/2`. A row with no amount (paid on delivery, not available,
  "Calculated for your address", loading) is never priced.
- **Rows move once.** `next_order/3` keeps a group's order while one of its rows is
  pending and works it out again only when the group is settled or the sort was just
  chosen. A row waiting for a retry or for the cap's window counts as pending, and
  #131 schedules a timer for each of those states, so a group cannot wait for ever.
- **Tab and sort events are safe to push.** An unknown tab or sort, or a payload of
  another shape, changes nothing. The two handlers read only assigns that both pages
  hold once mounted.
- **The selection events are the old ones.** `select_shipping` and
  `select_checkout_shipping` still carry `method_uuid`; the radio's `name` is never
  read by the server. A refused choice now flashes on both pages and bumps
  `data-choice`, so the radios are in the diff again.
- **Delivery times.** `eta_bounds/1` drops a negative bound, orders swapped bounds and
  treats a lower bound of 0 as none. The text and the sort key read the same bounds.
  The order pages show nothing where there is no bound left (`:if` now tests the text,
  not the map).
- **No inline script.** "Show" is `JS.push/2` and `JS.focus/1`, a `phx-click`
  attribute; the CSP lint passes.
- **Nothing left behind.** `estimates_status/1` and the cart page's
  `ShippingMethod.delivery_estimate/1` call are gone with no reference left; the admin
  list of methods still uses `delivery_estimate/1`.
- **Translations.** The 19 new `msgid`s, three of them plural, are translated in et,
  de, fr, ru and uk, and no entry is fuzzy.

## Findings

### NITPICK — the Table provider still turns one bound into an exact number of days

The PR makes a single bound read as what it is ("up to 5 days", "at least 3 days").
`Shipping.Providers.Table` fills the missing bound itself
(`%{min_days: min || max, max_days: max || min}`), so a table rate with only
"Delivery to (days): 5" still reads "Delivery in 5 days", while the same number in the
method's own field reads "up to 5 days".

**Not changed.** The provider is outside this PR, and its quotes are stored on carts
and orders in that shape.

## Not seen in a browser

The description lists these, and they are the part of the PR a test cannot show:

- the checked radio after a refused choice, with radios named per group;
- the focus after "Show";
- the layout at 320 px, with the tabs and the sort both scrolling sideways.

A pass by hand on the stand is worth doing before the release that ships it.

## Deliberately not changed

- **The group the shopper chose is forgotten when the checkout leaves the shipping
  step.** The list is empty meanwhile, so the selected method has no kind and the
  choice is reset; the sort is kept. On return the group of the selected method is
  shown, which is the sensible one.
- **The sort control stays when the visible group has one row.** It is shown for two
  or more methods in the whole list, so it does not appear and disappear as groups are
  switched.

## Gate

On the stack merged onto `main` (`c0bbdf0`), as the PRs are: `mix test` 6242 tests, 0
failures, 4 excluded.

With the fixes of the three reviews (#131: one test; #132: the picked city, four
tests, the guide's row) on top of that merge: `mix precommit` clean, `mix test` 6247
tests, 0 failures, 4 excluded.

The stack was merged onto `main` on 2026-12-16 in one merge commit that carries these
fixes. Its code is the tree the gate above ran on.
