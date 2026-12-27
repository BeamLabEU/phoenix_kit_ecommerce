# PR #140 — Shipments history and search, tracking and Pay now on My Orders, and module-wide fixes

- **Author:** Max Don (mdon)
- **State:** open at review time, head `e242f26`
- **Reviewer:** Claude, 2026-12-27, read as `73d7ff7...e242f26` and run merged onto `main`
  at `ae00c89` (core 3.14.1) in a scratch worktree

**Verdict:** safe to merge, with [`fixes.patch`](fixes.patch). It merges without conflict.
No critical or high finding. The patch applies to the merge of the PR with `main` and is
**not applied yet**: the code it changes is in the PR only. After applying it, run
`mix gettext.extract && mix gettext.merge priv/gettext --no-fuzzy` (only line references
move).

## Findings

### BUG - MEDIUM — images replaced while a migration downloads are lost

`ImageMigrationWorker` now downloads outside the transaction, which is right: the row lock
was held across the network. But the lock also kept the product's images still. A CSV
re-import that replaces `images` during the download is now followed by
`update_product_with_storage_uuids/2`, which clears `images` and `featured_image`. The new
URLs were never downloaded, so they disappear, and the product keeps the old pictures.

**Fix:** under the lock, compare the image URLs with those the download started from; when
they differ, write nothing and return `{:error, :images_changed}`, so Oban retries with the
current images. Test: `image_migration_write_test.exs`.

### BUG - MEDIUM — half of the click-saved settings still show the wrong state after a failed save

The new `toggle_rev` renders click-saved inputs under new ids after a failure. All 17
`<.setting_toggle>` rows (order emails, cart notifications, cart bar, sidebar, the
security switches) were left out, so they keep the bug the PR describes. Four error paths
(shop translations twice, stock tracking, warehouse lines by options) also still call
`put_flash` and never bump the revision, although their inputs carry it.

**Fix:** every row has a revised id and those paths use `toggle_failed/2`. The test now
checks every click-saved input on the page, so a new one cannot be forgotten.

### BUG - MEDIUM — a new-order notification can link to a page its reader may not open

Holders of `shop.manage_orders` are now notified. One without Billing access is linked to
`/admin/shop/carts`, which needs `shop.manage_carts` and refuses them.

**Fix:** Billing page with Billing access, Carts page with `shop.manage_carts`, otherwise
the shop dashboard. The README sentence follows.

### IMPROVEMENT - MEDIUM — `merge_guest_cart/2` can adopt a guest cart that is already finished

`adopt_guest_cart/3` takes the identity lock and looks for a user cart again, but writes the
guest cart from the struct read before the lock. A checkout or handoff that finished with
that cart in between leaves it `converted` or `merged`; it is then given to the user and
returned as active. The merge path already re-checks this. Nothing in this package calls
the function; hosts do.

**Fix:** the guest cart is read again `FOR UPDATE`, active and unowned; otherwise it is left
alone. Test: `guest_cart_adopt_race_test.exs`, on real connections.

### NITPICK — `option_keys/1` can still repeat a key

`["Option2", "!!!"]` gives `option2` twice, and the second option overwrites the first.
**Fix:** the positional key takes the next free number.

### NITPICK — a search on another tab still counts the whole History

`read_lists/1` passes `history: false` for the tab badges, but not in the second count,
which runs when a search or status filter is set. **Fix:** the same option there.

## Not fixed, for the record

- **Carts that already hold a price-on-request line keep its hidden price.** The PR stops
  new lines from carrying it. A line added before the upgrade keeps its stored `unit_price`,
  and so do the order and invoice made from that cart. A shop that uses price on request
  should check its open carts after upgrading. Rewriting stored lines is a data decision,
  so it is left to the maintainer.
- **The My Orders list has no Pay now button.** The PR title and description say it does;
  the button is on the order's own page. The behaviour is fine, the release notes should say
  "order page".
- **The storefront stops at page 100** (2400 products per listing). Products past that are
  reachable by category, filter or search only. This is a reasonable bound for a page that
  loads 1..N in one query.
- **Pruning abandoned assistant carts is now off after an upgrade**, where it ran before.
  Deliberate and documented; it belongs in the CHANGELOG entry.

## What was checked and holds

- "converting" as a writable status: only the conversion's own transaction sees it.
- Callers of the shipping and payment writes all handle the new `:cart_not_active`.
- Checkout creates orders as `pending`, so hiding drafts hides no shop order.
- Extreme exponents in `?price_min=`: decimal 3.2.1 refuses to parse them.
- The search pattern escapes `%`, `_` and `\`.

## Validation, with the patch applied

- `mix precommit` passes.
- Full suite in three partitions on private databases: 6524 tests, 3 failures, all
  `assert_receive {:ready, _}` timeouts in the cart race tests, which need more connections
  than the `PGPOOL=5` used. Both files pass alone with `PGPOOL=10`.
- The five new or extended tests fail on the PR without the patch and pass with it. The
  History count has no test of its own.
- Not checked in a browser: that the new ids reset a toggle visually.
