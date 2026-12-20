# 0.19.0 release review

- **Reviewer:** Claude (Opus 5.5), 2026-12-20
- **Range:** `0.18.0..ea75ca4` (Hex 0.18.0, 2026-12-12, to `main` with the version bump
  `2b9b1a5` and the dev_docs move `ea75ca4`), 90 commits
- **Method:** four read-only reviews by area, run in parallel: the guest account link; shipping
  estimates, city and comparison; pickup, delivery line and checkout; dependencies, the
  #120/#122/#123 review fixes and release metadata. Every finding below was checked against the
  code before it was fixed or kept. The per-PR reviews of #131–#136
  (`dev_docs/pull_requests/2026/131-…` to `136-…`) were read first; what they cover is not
  repeated here. This review looks for what they could miss: seams between the six PRs, the
  commits after their merge, the core 3.13 floor and the lockfile.
- **Verdict:** ready to publish once the fixes below are in. No bug found. One security-related
  improvement (registration closed) and the CHANGELOG gaps are fixed. The rest is left open
  below, and none of it blocks the release.
- **Fixes:** in the commit that carries this document.

## What is in the release

| Area | Commits |
|---|---|
| Shipping estimates before selection | PR #131 |
| "Deliver to": the city of the order | PR #132 |
| Comparison list of shipping methods | PR #133 |
| Pickup methods without a buyer address | PR #134 |
| The order emails' delivery line names the method once | PR #135 |
| Opt-in guest account (`shop_guest_account_mode`) | PR #136 |
| Order page poll for orders without an account | `06f2ade` |
| Review fixes of #120, #122, #123 (released in 0.15–0.17) | `0cefbc0` |
| Core floor 3.13.0; lock: core 3.13.0, AI 0.33.0, catalogue 0.52.0, comments 0.10.0 | `2b9b1a5`, `35b77ee`, `e1bd5b0`, `c0bbdf0`, `372c7b9` |

## Findings

### IMPROVEMENT - MEDIUM — the guest account link made accounts while the site took no new ones (fixed)

Under `opt_in`, `GuestAccountClaim.classify(nil, …)` called `Auth.create_guest_user/1` whatever
core's `allow_registration` said, and `guest_account_choice?/0` checked only
`magic_link_login_enabled`. Core's contract for any flow that creates accounts
(`PhoenixKit.Module`, the sign-in methods section) is to respect `allow_registration`, and its
own magic-link registration checks it.

**Scenario:** a host turns registration off and keeps sign-in links on. The checkout still
offers "Create an account". Any guest who ticks it and uses the link gets a new, confirmed
account and is signed into it.

**Fix:** `GuestAccountClaim.registration_open?/0` reads `allow_registration` (closed on a read
error). `guest_account_choice?/0` requires it, so the checkbox is not offered. `classify(nil, …)`
refuses when registration is closed, also after the link went out. The link is then spent and
the order stays without an account, as for every other refusal. An existing account is still
attached as before. Tests: "no account is offered while the site takes no new accounts" and "a
link used after registration closed makes no account" in `guest_account_mode_test.exs`. The
engineering guide's settings entry and its "Guest accounts" note say so.

`always` mode creates its unconfirmed stub accounts regardless of `allow_registration`. That is
the 0.18 behaviour, unchanged here, and is left open below.

### IMPROVEMENT - MEDIUM — the CHANGELOG entry left out what hosts can see (fixed)

The #134 review listed release notes that the first draft of the 0.19.0 entry did not carry:

- a guest's `billing_snapshot` no longer stores blank fields as `""`, for every guest order;
- `{{billing_address}}` is empty for a snapshot that holds only a country.

The draft also omitted the `pickup` field in the cart view, the shipping options and the
order export, the `:order_page_poll` config, the new public functions and the allow-registration
rule. It listed `:shipping_lookup_interval` as new, but that key existed in 0.18.0. All of
this is corrected.

### IMPROVEMENT - MEDIUM — a pickup method was listed under "Other", never under "Pickup point" (fixed)

`ShippingComparison.rows/6` took a row's group only from the service's `destination`
(`Web.ShippingCity`). A #134 pickup is a fixed method with no service, so it was `:none` and
landed in "Other", beside flat-rate delivery to an address. The "Pickup point" tab and its
"from" price left out the shop's own pickup.

**Fix:** `rows/6` puts a `ShippingMethod.pickup?/1` method in the `:pickup_point` group.
`ShippingCity` keeps it at `:none`, so a pickup alone does not show the "Deliver to" field.
Test: "a pickup method is in the pickup group, though it has no service".

### NITPICK — `:cart_not_found` had no `Errors.message/1` clause (fixed)

`lock_merge_pair!/2` (`0cefbc0`) and `CartMove` roll back with `:cart_not_found`. No user sees
it today, because core ignores the merge result and the handoff maps it, but AGENTS.md requires
the clause. Added, pinned in `errors_test.exs`, and translated in et, ru, de, fr and uk.

### NITPICK — README: MCP also needs core's `api_mcp_enabled` (fixed)

Core 3.13 adds an MCP switch, on by default. When it is off, `/mcp/public` answers 404. The
README feature list now says so.

### IMPROVEMENT - MEDIUM — the confirmation-gate checks were dead under the 3.13 floor (fixed)

`CartTools.gate_available?/0`, `CartTools.replay_available?/0` and
`API.confirmation_available?/1` looked for core functions that every core the floor admits
has (they are in 3.12.0 too), so they were always true. Removed at the user's request, with
the flag arguments of `API.tools`, `OrderTools.tools` and `CartTools.tools` and the tests that
fed them `false`. The tools are now always offered; the CHANGELOG lists the removed functions.

## Left open

| Severity | Finding | Why open |
|---|---|---|
| IMPROVEMENT - MEDIUM (low likelihood) | The pickup rule and the order line read the method at different moments (`validate_billing_completeness/2`, `build_order_line_items/1`), and nothing locks the method row. An admin who unticks "Pickup" during a conversion can produce an order with no address whose line says `"pickup" => false`. | A window of milliseconds, and only an admin edit opens it. The fix is one locked read of the method for every step of the conversion. |
| IMPROVEMENT - MEDIUM | `always` creates unconfirmed stub accounts even with `allow_registration` off. | Unchanged 0.18 behaviour. Changing it alters what `always` means; this is the owner's decision. |
| NITPICK | The settings card still says "Admin API" and "switched on/off". Core 3.13 calls it "Private API (with a key)", and the tab "Access and modules". | New strings need five translations. The stale template comment is corrected. |
| NITPICK | A 0-priced pickup without `free_above_amount` shows "€0.00" with "Cheapest" rather than FREE. | Nothing is mischarged. It shows more often now that 0-priced pickups exist. |
| NITPICK | "Deliver to" stays shown while a pickup is selected. | Harmless: the city never reaches the order. |
| NITPICK | The order page's "reload" hint appears only with `?payment=success`. Without it, polling stops silently after 15 minutes, and polling continues if the order disappears. | The text shown is still true, and polling is bounded. |
| NITPICK | Guest account: the GET card offers the button while sign-in links are off; attaching the order sends no billing `order_updated` broadcast (documented in the guide); confirming through the link logs no core `user.email_confirmed` row; a mode change mid-checkout can break the page's promise. | Small, or needs a mid-checkout admin change. |
| NITPICK | `toggle_guest_account_mode` writes the opposite of the page's state, not the submitted value (as `toggle_require_phone` does). | Older pattern, only affects a stale tab. |

## Checked and sound

- **Core 3.13.0.** `console_items/0` and `sign_in_methods/0` are optional callbacks. V240/V241
  are core tables only. Offline mode, Ueberauth and geolocation do not touch the shop. Every core
  function the new code calls exists in 3.12.0 and 3.13.0. The floor is 3.13.0 because the
  release is locked and tested against it. `mix compile --force` gives no warnings.
- **AI 0.33, catalogue 0.52, comments 0.10.** Their removals (`Dictate.recorder_available?/0`,
  `HeaderTrail.record_crumb/1`) are not used here. Comments comes in only through Warehouse.
- **`0cefbc0`.** `merge_guest_cart/2` locks both carts in uuid order in one statement, as
  `CartMove` does, takes no advisory lock and never touches `api:` carts, so there is no
  deadlock with the claim POST, the handoff or a second sign-in. Untyped catalogue options are
  repriced as fixed. All nine reprice refusals have pinned `Errors` clauses.
- **Guest account link.**
  - The token is 32 random bytes, stored only as a SHA-256, compared with `secure_compare`, with
    an expiry and bound to the mailed address.
  - Single use: an address lock, then a `FOR UPDATE` re-check.
  - The account is decided from the order's email at redemption, never from the browser.
  - Registered-unconfirmed, service and deactivated accounts are refused.
  - The POST is CSRF-protected, and every refusal gets the same answer.
  - Activity rows carry no PII.
- **Shipping.**
  - Estimates are display only.
  - Pickup and pay-on-delivery methods are never estimated, never FREE and never "Cheapest".
  - Money is Decimal throughout.
  - Stale async messages are dropped, and every public event has a fallback clause.
  - ETS keys are admin-configured, not user input.
  - City text validation holds.
- **Pickup and conversion.**
  - Only the checkout converts a cart. The cart API places no orders.
  - Billing accepts an order without an address (tax from the billing country).
  - A pickup is never auto-shipped.
  - The `{{delivery}}` value is escaped.
  - Old order lines fall back correctly in every language.
- **Release metadata.**
  - The pin is `>= 3.13.0 and < 4.0.0` everywhere.
  - The lock matches the CHANGELOG.
  - The package file list covers every new file.
  - Gettext: the `.pot` is up to date, and no entry in et, ru, de, fr or uk is fuzzy, empty or
    a copy of the English.

## Gate

- `mix precommit`: clean (compile `--warnings-as-errors`, format, credo `--strict`, dialyzer).
- Full suite against a private database (`PGPOOL=10`): 6374 tests, 0 failures, 4 excluded (the
  usual dependency tags). The guest account, errors and comparison files were run again after
  the last edit: 120 and 52 tests, 0 failures.
- Not run: a browser. The comparison grouping is covered by unit and LiveView tests only.
