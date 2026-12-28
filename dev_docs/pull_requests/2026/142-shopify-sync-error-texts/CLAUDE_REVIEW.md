# PR #142: Explain Shopify sync failures and keep error details out of logs and records

- **Author:** timujinne
- **State at review:** open, head `992d9b8d`; merged into `main` on 2026-12-28 with the fix below
- **Reviewer:** Claude (Opus 5.6), 2026-12-28
- **Verdict:** merged. One finding fixed right after the merge, two left on record.

## What was checked

- Every place an error term from the Shopify sync reaches a log line, an Oban
  error, the stored progress record, the broadcast or the page. All go through
  `Shopify.ErrorDetail`; none prints a term whole.
- `shopify_connection/0` now keeps `uuid` and `name` only. Every reader of the
  assign uses just those two; `shop_domain_invalid?/1` reads the credentials
  by uuid.
- The sentences for image failures against the reasons `ImageDownloader`
  returns, and those for the storefront against `StorefrontClient`'s.
- The new strings in de, et, fr, ru and uk: none empty or fuzzy, placeholders match.

## Findings

### IMPROVEMENT - MEDIUM: a crash before the first product leaves the previous result on the page

`ShopifyMediaSyncWorker.perform_run/2` catches a crash, logs it and returns
`{:error, cause}`, but does not write a progress record. Only the two inner
`rescue` blocks do, and they cover neither the steps before the loop (building
the item index, `fetch_products/2`) nor an exit or a throw inside it.

- A crash while reading the products keeps the last run's record. The page goes
  on showing, for example, "120 synced, 0 errors" for a run that failed.
- An exit or a throw outside a single product's own handling leaves
  `"finished_at" => nil`: an open page shows the sync as running until it is
  loaded again.

The gap is older than this PR, but the PR moves crash handling to
`perform_run/2`, which is the place to close it. Reproduced with a test: the
record still held the earlier failure after the crash.

**Fixed:** `perform_run/2` records every crash (`record_crash/2`), the two
inner `rescue` blocks it replaces are gone, and a test covers it. `run/3` called
directly no longer records a crash; only tests call it that way.

### IMPROVEMENT - MEDIUM: a refused product update still has no reason anywhere

"Could not update %{title}'s %{field}." and "Could not add %{count} products"
neither name a cause nor leave a log line: `Sync.apply_changes/3` drops the
reason. `ErrorDetail.describe/1` now makes a safe line possible
(`Ecto.Changeset (slug: unique)`). Older than this PR and outside its scope;
not fixed, suggested as a follow-up.

### NITPICK: a crashed check is logged twice

`run_check/1` logs the crash with its stacktrace, then `handle_async/3` logs
"Shopify check failed: {:check_crashed, …}" for the same event. Harmless; left.

## To keep in mind when releasing

The advice in the PR description, to issue a new Shopify access token on any
site where a check or sync has failed before, belongs in the CHANGELOG entry.
Nothing here cleans old logs or records.

## Validation

On the PR's head merged with `main` (`d8419c4`):

- Full suite: 6612 tests, 0 failures, 4 excluded. This is the run the PR
  description lists as pending.
- `mix format --check-formatted`, `mix compile --warnings-as-errors`,
  `mix credo --strict`, `mix dialyzer`: clean.
- After the merge, with the fix: the same checks clean, and the full suite in 8
  parallel partitions, 6613 tests. One test of `shopify_sync_scope_test.exs`
  failed there on `render_async`'s 100 ms limit under that load; the file then
  passed 9 of 9 runs and its whole partition passed on a rerun.

Not checked: a browser, a live store.
