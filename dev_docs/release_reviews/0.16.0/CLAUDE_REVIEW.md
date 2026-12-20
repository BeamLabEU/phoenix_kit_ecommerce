# Changes since Hex 0.15.0 — review

Reviewed 2026-11-29 against `main` at `d54e505` (`git diff 0.15.0..HEAD`).
Reviewer: Claude.

Scope: the shipments feature (PRs #125 contract and registration, #126 admin
page and label route, #127 tracking, auto-registration and the shipped email,
with their follow-up fix commits), the storefront CSP fix (`0bbe399`,
`f0a7475`), the index breadcrumbs setting (#124) and the dependency bumps.
Four read-only reviews by area (registration core; tracking and emails; admin
web; storefront, CSP, buyer pages and deps), each finding checked against the
code before it was fixed. The Codex reviews of #125–#127 were not re-reported.

No CRITICAL or HIGH findings. V7 has not shipped to Hex, so its shape was still
changed here (see the note at the end).

## Registration core (`shipments.ex`, `shipping.ex`, V7)

### BUG - MEDIUM — a carrier answer the columns refuse loses a registration

`tracking_number`, `carrier_ref` and `carrier_label` were `varchar(255)`, and
nothing checked type, length, UTF-8 or NUL in the carrier's answer (nor in
`extra`, which is JSONB and rejects `\u0000`). Any such value made
`store_outcome`'s write raise: the parcel existed at the carrier, the row stayed
`creating`, and the sweep made it `unknown`. **Fixed:** the three columns are
`text` in V7; `Codec.text/1` and `Codec.storable/1` clean the strings (valid
UTF-8, no NUL, trimmed; numbers become text, other types `nil`) in
`normalize(:shipment)`, and `extra` is cleaned recursively at the store.
`filled?/1` trims, so `" "` is not an answer. `web_url/1` refuses invalid
UTF-8 and control characters.

### BUG - MEDIUM — admin input raising inside the write

A pasted tracking number over 255 characters, or a NUL in a corrected name or
phone, raised Postgrex inside `resolve` / `under_paid_order` and crashed the
Shipments page. **Fixed:** `enter_tracking_number/3` and `sent_data/4` clean
their input with `Codec.text/1`; a typed tracking number over 255 characters
answers `:invalid_tracking_number`.

### IMPROVEMENT - MEDIUM — the carrier context took the admin's locale

`order_context` passed no `:locale`, so the admin's UI language (or the Oban
job's default) was frozen into `context_snapshot` and reused for cancel, labels
and tracking. **Fixed:** the buyer's `checkout_language`, resolved by
`Notifications.buyer_language/1` as the order emails do; an order without one
behaves as before.

### IMPROVEMENT - MEDIUM — a cancel confirmed by the carrier and not recorded

When the local write after a confirmed carrier cancel missed (tracking moved
the row, or two admins cancelled at once), the admin read "reload and try
again" and nothing recorded the cancel. **Fixed:** a warning (uuid and status
only), an unconditional `cancelled` event, and `:cancelled_at_carrier_not_recorded`;
if another writer had already cancelled it, `{:ok, shipment}`.

### NITPICK — `begin_shipment/2` and `retry_shipment/2` inside a transaction

Both ask the carrier and turn a unique violation into a tuple, which would
poison a caller's transaction. **Fixed:** both call `refuse_transaction!/1`.

### NITPICK — V7 indexes

No query filters on `tracking_number`; the `(status, last_tracked_at)` index
could not give `tracked_shipments`' `NULLS FIRST` order. **Fixed:** the first
is dropped from V7, the second is `last_tracked_at NULLS FIRST`.
`expected_schema.ex` was regenerated: its `@chain_hash` had not been updated
when V7 was added.

### Not changed — phone normalised against the shipping country

A reviewer suggested the billing country. The phone sent is the recipient's,
who is at the destination; a buyer sending to someone else types that person's
number. Neither country is right in every case, and the shipping one is right
in the common one. Left as is.

## Tracking, auto-registration, shipped email

### BUG - MEDIUM — a tracking update lost for good

The provider contract lets an adapter report only changes, but the code assumed
a missed write would be found again next run. Two overlapping runs (the worker
had no `unique`; a run longer than 30 minutes overlaps the next) dropped the
later one's update as `:shipment_changed`, and that adapter never repeated it.
**Fixed:** a missed write re-reads the row and weighs the update once more
(`reweigh/2`); `ShipmentTrackingWorker` is unique while incomplete for six
hours. The window is finite on purpose: with `period: :infinity` a run orphaned
in `executing` on a host without `Oban.Plugins.Lifeline` would stop tracking
for good.

### IMPROVEMENT - MEDIUM — a completed no-op email job blocked a later queue

`OrderEmailWorker`'s `unique: [period: :infinity]` covered completed jobs, so a
shipped email that completed as a no-op blocked the legitimate one queued later
(e.g. on `delivered`). Once-per-shipment is the `buyer_shipped:<uuid>` mark
claimed under the order lock, not the job. **Fixed:** `states: :incomplete`;
tests pin that a later job inserts and a sent email is not sent again.

**Not done:** a recovery pass for a shipped email whose queueing raised (it is
inside the status write's transaction, so both roll back, or for providers
without `track/2` it is rescued and logged). It needs a sweep over `shipped?`
shipments without a mark or a job; recorded here as a follow-up.

### NITPICK — auto-registration with the shop disabled

`ShipmentAutoCreateHandler` checked only `shop_shipping_auto_create`. **Fixed:**
it also requires `PhoenixKitEcommerce.enabled?/0`, as the tracking worker does.

### Not changed — email order

With auto-registration and a provider without `track/2`, "on its way" can reach
the buyer before "payment received" (two billing jobs on `default`, no order).
Rare and harmless; not worth a dependency between the jobs.

## Admin web (`web/shipments.ex`, editor, label route, settings)

### IMPROVEMENT - MEDIUM — the editor's corrections lost on a local refusal

`submit_editor` closed the editor before the call, so a refusal that writes no
row (`:invalid_destination`, `:pickup_point_unavailable`, `:invalid_recipient`,
`{:destination_rejected, _}`) made the admin retype everything. **Fixed:** the
form is kept while the call runs and reopens with the error.

### IMPROVEMENT - MEDIUM — no audit row for a row that was changed

`logged/3` wrote Activity only for `{:ok, %Shipment{}}`; a register or retry
whose row was written but whose submit errored logged nothing. **Fixed:** the
page runs `begin_shipment` + `submit_shipment` (what `register/2` does) and
logs those with `"outcome" => <error tag>`.

### IMPROVEMENT - MEDIUM — the label download trusted the carrier's type

The carrier's `content_type` went to `send_download` and chose the extension
(`text/html` → `.html`). **Fixed:** an allowlist (PDF, PNG, GIF, JPEG, ZPL,
EPL, text, octet-stream); anything else is `application/octet-stream` with
`.bin`; `x-content-type-options: nosniff` on the response.

### IMPROVEMENT - MEDIUM — the editor opened after the key was revoked

`handle_async(:draft, …)` opened the editor (recipient contact details) without
`Authz.can?`. **Fixed:** checked, denied without the key.

### NITPICK — smaller fixes

- Crafted `filter` / `remove_parcel` params (maps) raised; only binaries are taken.
- `{:cancel_unconfirmed, "interrupted"}` put an English word into a translated
  sentence; now `:cancel_interrupted` with its own message.
- A non-UUID id in `open_register` / `open_retry` raised in the draft task and
  read "the carrier did not answer"; now not found.
- `toggle_shipping_auto_create` logged `resource_type: "settings"`; now `"setting"`.
- A late pickup-point list of the previous city stayed clickable; `points`
  is cleared when a lookup starts and a late result is ignored.

### Not changed

- The Carrier column shows the stored service id; readable ids are the
  provider's choice.
- `load/1` reads the shipping methods up to three times a refresh; cheap at
  real sizes.

## Storefront, CSP, buyer pages

### NITPICK — the confirmation page's badge was always yellow

Its text follows the shipment ("Delivered", "Shipped") but its class was a
fixed `badge-warning`. **Fixed:** `StatusLabels.order_badge_class/1`, now
shared by the order list, the order page and the confirmation page (the two
copies of the mapping are gone; `paid` is green, `confirmed` blue).

### NITPICK — a blank tracking number rendered its label

**Fixed:** the label renders only for a non-blank number.

### IMPROVEMENT - MEDIUM — the CSP fix needs the host's module JS bundle

The sidebar's clear button and the image fallback now live in
`priv/static/assets/phoenix_kit_ecommerce.js`, which a host loads only through
core's `:phoenix_kit_js_sources` compiler and `phoenix_kit_modules.js` (core
warns when the compiler is missing). **Documented** as an upgrade note in the
CHANGELOG; not restructured.

### Not changed

The image fallback flickers on a patch (as the old inline handler did); an SVG
broken before the script ran stays broken (deliberate); the CSP lint does not
catch `setAttribute("onclick", …)` (nothing does that); `buyer_shipments/1` in
`mount/3` follows those pages' existing pattern.

## Checked and fine

Claim / compare-and-set / sweep of a submission attempt and its lock order; no
carrier call inside a transaction; V7 idempotent and prefix-aware with
`uuid_generate_v7()`; every error atom has an `Errors.message/1` clause; a
raising auto-create handler cannot break payment (its own billing job); status
never moves backwards; bounded runs; no PII in logs or Activity; every admin
event through `Authz.authorize` → `gated_event`; no queries in the Shipments
page's mount; gettext catalogues complete; breadcrumbs setting default and
gate; buyer access checks; tracking links `http(s)` only; core pin unchanged.

## Note on V7

V7 changed shape after it was on `main` (column types, one index dropped, one
redefined). Every statement is `IF NOT EXISTS`, so a database that already ran
the earlier V7 from `main` keeps `varchar(255)` and the old indexes. No Hex
release carried V7, so only a host tracking `main` is affected; such a host
can `ALTER COLUMN ... TYPE text` by hand.

## Validation

`mix precommit` passes (compile `--warnings-as-errors`, format, `credo --strict`,
dialyzer). Full suite on a fresh database: 5769 tests, 0 failures, 4 excluded
(the `:old_catalogue` / `:no_catalogue` admin API families).
