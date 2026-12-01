# PR #128 — Offer the billing address as the delivery place at checkout

**Author:** timujinne · **State:** merged 2026-12-01 (`02bfa1e`) · **Reviewed:** 2026-12-01

The checkout builds a `Shipping.DestinationSuggestion` from the billing form data (a
guest or "new details") or the selected saved `BillingProfile`, and passes it to the
`ShippingDestinationPicker` as a `suggestion`. The picker fills only blank fields once
per editor session, starts one city search with the billing city, and auto-chooses a
city only when the carrier's whole answer holds exactly one city of that name. The
choice is stored through `Shop.update_suggested_shipping_city/2`, which re-checks
destination, country, method and service under the cart row lock; the destination is
marked `"shipping_destination_suggested"` on the cart, an explicit write clears the
marker, and entering the shipping step drops a stale suggested city when the billing
city changed.

**Verdict:** merged. No bug found; one test-coverage gap closed (below). The Codex
review's three findings (billing change discarding a matching manual city, the
cross-tab write race, punctuation-only city names) were re-checked against the code
and are fixed.

## Checked, fine

- **The write-side race is closed at the lock, not in the component.**
  `store_shipping_destination/3` with origin `:suggestion` runs `suggestion_current?/3`
  inside the transaction on the locked row: a non-nil suggestion replaces only an
  EMPTY stored destination; a `nil` (clear) is allowed only when the stored destination
  is still the suggested one AND still what the caller's cart holds, and only when
  country, method and service all match the caller's view. Anything else rolls back
  to `{:error, :invalid_destination}` and broadcasts nothing.
- **The marker cannot outlive its destination.** `CartQuote.put_destination/2` deletes
  `@suggested_key` on every write, so a manual choice — even of the same city — clears
  it; `mark_suggested/1` is applied only for non-nil suggestion writes; `drop_all/1`
  drops it too. The marker therefore never exists without a stored destination.
- **The stale-city drop is conservative.** `drop_stale_suggested_city/3` fires only for
  a bare-city destination (no point, no address) that is marked suggested, and only
  when the stored city no longer names the new billing city — `same_city?/2` ignores
  case, surrounding blanks and diacritics via the transliterating slug, and refuses
  empty, punctuation-only and invalid-UTF-8 names (pinned, incl. `"北京"` == `"北京"`
  and non-Latin scripts compared as-is). A point, an address or another city on the
  cart is the shopper's and stays.
- **The suggestion is offered once per editor session and never submitted.**
  `apply_suggestion/2` runs from `seed_editor/1` only; it fills blank form fields only,
  puts the city into the search box (search services) or the city field (manual
  services) only when the cart holds no part of a place, and starts the one suggested
  search. Typing (`locality_search`), changing the city (`change_locality`) or picking
  one (`pick_locality`) all call `drop_suggestion/1`, and `suggested_locality/2` is a
  second line of defence: it requires the current query to still be the suggested one,
  nothing stored, and exactly one same-city match in the whole (uncapped) answer.
  Failures of the suggested search or of the automatic store are silent — the list
  stays and the shopper clicks (pinned).
- **The lookup clock is kept across editor sessions of one mounted component.**
  `reset_editor/1` clears `pending` but keeps `at`/`timer`, so a service switch's
  suggested search obeys `:shipping_lookup_interval` like typed text; a freshly
  mounted component (the step re-entered) starts with no clock, and that one search is
  bounded by the facade (cache by lowercased query, `Shipping.RateLimit` per provider
  per node) — all documented in the picker's moduledoc and the engineering reference,
  and pinned by "quick service switches ask the carrier no faster than the lookup
  interval" and "the page before it connects fills the box and starts no search".
- **`DestinationSuggestion` is a careful guess.** Caps match the picker's inputs
  (city 64, fields 255, `String.slice/2` like the search box), invalid UTF-8 counts as
  absent, no city and no address line means no suggestion. The address split takes a
  house only at the very end/start of the line with no other digit in the rest
  (a longer digit run is a postcode), an apartment after a dash, after a comma only
  in apartment shape (bare ≤3 digits or an apartment word + ≤4 digits; "M4"-style
  district codes excluded on purpose), and the second line only when the first gave
  no apartment and it is not the billing postcode. A house/apartment whose digits are
  the billing postcode's leaves the line whole. ~40 whole-line and split cases are
  pinned, from both `from_billing_data/1` and `from_profile/1`.
- **Checkout side:** `billing_suggestion/1` returns `nil` when the payment asks for no
  billing details; with "new details" it reads the form data, otherwise the selected
  profile (the selected one of several — pinned). `assign_shipping_step/1` applies the
  billing country first, then drops a stale suggested city, then re-suggests; the cart
  page passes no suggestion (pinned: it offers nothing).
- **Test hygiene:** the shipments tracking test now clears the process-global
  `Providers` cache around its provider registration, so a cache filled by an earlier
  test cannot leak into it.

## Improvement applied

- **IMPROVEMENT - MEDIUM (test gap, fixed).** `suggestion_current?/3`'s four
  re-checks under the cart row lock were pinned only for the destination. Added
  `shipping_picker_test.exs` "an automatic write for a cart view the shopper has since
  changed is refused": with a stale cart struct, `update_suggested_shipping_city/2`
  answers `{:error, :invalid_destination}` and stores nothing after the method, the
  country, or the service changed on the row. Each of the three scenarios fails for
  its own guard — a fresh view succeeds in the neighbouring test.

## Deliberately not changed

- The apartment-word list contains `"bus"` (pinned by a generated test). It is odd but
  harmless — the suggestion only fills blank form fields the shopper sees and edits —
  so it stays as shipped.
- `update_suggested_shipping_city/2` is `@doc false` but public on the context module:
  consistent with the scope-less cart functions around it and not exposed through the
  public API tools.

## Validation

- `mix compile --warnings-as-errors`, `mix format --check-formatted`,
  `mix credo --strict`, `mix dialyzer` — clean (locked deps: core 3.10.0).
- Focused: `shipping_picker_test.exs` (incl. the new guard test),
  `destination_suggestion_test.exs`, `shipments_tracking_test.exs`, and the PR #129
  suites — all green.
- Full suite: `PGPOOL=8 mix test --max-cases 6`, seed varies, on a freshly reset test
  database (`mix test.reset`): **5,953 tests, 0 failures, 10 excluded**.
  Two environment artifacts seen in earlier runs are worth recording: run under a
  PTY, Logger colour escapes leak into `capture_log` and fail
  `image_downloader_test.exs`'s `refute log =~ "\e["`; against a test database created
  before the unshipped V7 changed the shipments columns to `text`,
  `shipments_test.exs`'s 300-character `carrier_label` hits `varchar(255)` and fails —
  `mix test.reset` is the documented remedy. Neither is a code defect; both pass on a
  fresh database over a plain pipe.
