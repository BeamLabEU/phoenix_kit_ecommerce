# PR #131 — Show shipping estimates on every method row before selection

- **Author:** timujinne
- **State:** open at review time, head `af23dd8`; first of a stack of three (#132 and
  #133 contain its commits)
- **Reviewer:** Claude, 2026-12-16, read as `main...af23dd8` and run as the whole
  stack (`d9f892e`) merged onto `main` at `c0bbdf0` in a scratch worktree

**Verdict:** safe to merge. No bug found. One test gap (closed with the merge) and one
limit of the page that the description states more favourably than the code behaves.

## What was checked

- **The binding quote is untouched.** `cart_rate_request/3` is split into
  `cart_request_parts/2` and `method_rate_request/4` and builds the same struct, field
  for field. `present_state/3` is split into `present_quote/4` and
  `method_presentation/3` and answers the same map. A caller's `context_opts` cannot
  mark a binding quote as an estimate: `:estimate` is dropped beside `:currency`,
  `:country` and `:service`.
- **Nothing is stored.** `present_shipping_estimate/3` classifies the answer with
  `CartQuote.entry/4` and prices it with `present_quote/4`, and writes nowhere. A
  fallback entry and the two inconclusive business errors answer `:none`, never the
  method's own price.
- **The estimate bucket really limits.** The estimate bucket's key is a tuple, and
  `take/2` rescues `ArgumentError` as `:ok`, so a match spec that ETS refused would
  limit nothing and say nothing. `{:const, key}` is accepted: `select_replace` with a
  tuple key replaces the row on OTP 28. See the first finding for why no test showed
  this.
- **A superseded wave cannot fail the rows of its successor.** On the locked LiveView
  (1.2.18) `cancel_async/3` unlinks and kills the task and leaves the key, and
  `start_async/3` puts the new reference under it, so the `:DOWN` of the old wave is
  dropped by `prune_current_async/3`. `handle_async/2` marks `:loading` rows `:failed`
  only for the wave that owns them. A list without rows cancels with no successor; its
  `{:exit, _}` then finds no `:loading` row.
- **Every row answer is tied to its wave and key.** A late answer of an older wave, or
  one for a key the row no longer has, matches no clause of `handle_info/2`.
- **A row crash cannot take the page down.** The row tasks are linked to the wave task
  and the wave task to the page, so `ask/4` catches everything, and a row that runs out
  of time is killed by the stream and reported `:failed`.
- **The timers cannot loop.** A capped wave schedules the window's end. A limited row
  that is not yet due schedules its own time, and the wave that fires then finds no
  later row. `schedule_within/2` treats a timer that already fired as absent and
  replaces its reference, so the message still in the mailbox is ignored.
- **The node-wide memo holds only the timeout.** `listed_shipping_service/3` calls
  `Cache.fetch/4` with a TTL of 0, and `shipping_service/3` answers a 3-tuple that no
  `store/4` clause takes, so no context (and no credentials) reaches the table.
- **The mismatch report compares like with like.** The key of a row does not hold the
  destination, so the estimate and the cart's own quote are compared for the same
  service, parcels, declared value, COD amount and currency.
- **Translations.** The one new `msgid` is translated in et, de, fr, ru and uk, and no
  entry is fuzzy.

## Findings

### IMPROVEMENT - MEDIUM — no test spends the estimate bucket through `take/2`

Every test of the estimate bucket empties it by hand
(`:ets.insert(@table, {{provider, :estimate}, 0, future})`), in `rate_limit_test.exs`
and in `facade_test.exs`. A bucket emptied that way answers `:rate_limited` before the
compare-and-set runs, so the one line that differs for a tuple key
(`[{{{:const, key}, left, now}}]`) is never executed with one.

Checked by taking `:const` out: all 121 tests of the two files still pass, and the
estimate bucket then lets every call through, because the `ArgumentError` is rescued
as `:ok`.

**Fix (applied with the merge of the stack):** a test in `rate_limit_test.exs` that takes a burst of three from
an estimate bucket of rate 3 and expects the fourth to be refused, and the lookups'
bucket to be untouched. It fails without `:const`.

### IMPROVEMENT - MEDIUM — a failed estimate, or a failed service lookup, stays failed until the cart changes

The description says a failed service lookup "is retried after 30 s". The 30 seconds
are only the earliest moment: `requests/3` works the requests out again when the cart,
the methods or the locale changed, and nothing else calls it. On a page the shopper
only looks at, a method whose `services/1` timed out once gets no estimate at all.

The same holds for the answer itself. Only `:rate_limited` is asked again. A timeout,
an HTTP error or a row that ran past its 5 seconds is kept as the answer of its key,
and the row reads "Calculated for your address" for as long as the key lives.

Nothing is charged wrongly: the row falls back to today's text, and selecting the
method takes the binding path. It is the display that never recovers.

**Not fixed.** It needs a timer that rebuilds the requests and a rule for how often a
transient answer is asked again, inside the wave cap. The description lists "estimates
do not expire within a page session" as not built, and this belongs with it. The
wording in the description and in the moduledocs ("a failed lookup for 30 s") should
say "not before 30 s, and only when the cart changes".

## Deliberately not changed

- **A row asked again costs the carrier a second call while the first still runs.**
  Cancelling a wave stops its tasks, not the facade's worker. The moduledoc says so,
  and the debounce, the cap and the bucket bound it.
- **`shipping_estimate_requests/3` runs in the page's process.** A provider whose
  `services/1` hangs costs one page one lookup timeout (2 s); the node-wide memo then
  answers the others at once. The cart's own snapshot already made the same lookup for
  the selected method.

## Gate

On the stack merged onto `main` (`c0bbdf0`): `mix test` 6242 tests, 0 failures, 4
excluded. With the fixes of the three reviews: see #133's review.
