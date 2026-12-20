# PR #136 — Guest checkout: make the account only once the buyer proves the address (`shop_guest_account_mode`)

- **Author:** timujinne
- **State:** open at review time, head `1c5625a`, merged on 2026-12-20 with the
  documentation below
- **Reviewer:** Claude, 2026-12-19, read as `3d5cefb...1c5625a` and run merged onto
  `main` at `e1bd5b0` in a scratch worktree, alone and as the stack #134 + #135 + #136

**Verdict:** safe to merge, with the documentation below (applied with the merge). No
bug found in the claim flow: nothing is created, confirmed, attached or signed in before the link is used, and
the link cannot be turned against an account its holder does not own. What is missing
is said nowhere a host reads: the link's token is in the request path, so it reaches
the host's request log, and the log filter the README gives covers the cart claim link
only.

## Findings

### IMPROVEMENT - MEDIUM — the link's token reaches the host's log, and the documented filter does not cover it

The link is `/checkout/account/:order_uuid/:token`. The path is written before any
controller runs, by the endpoint's request logger and by core's `RequestTimer`, exactly
as for `/checkout/claim/:token`. The engineering reference and the README describe that
for the claim link and give a `:logger` filter that drops lines containing
`/checkout/claim/`. The PR adds the second link and changes neither text.

This link is the stronger credential of the two. The claim link moves a cart. This one
signs its user in, to the account that holds the order's email, an existing confirmed
one included. Whoever reads the log within the link's lifetime (core's sign-in link
lifetime, 15 minutes by default) can press the button before the buyer does.

Core's own sign-in link (`/users/magic-link/:token`) has the same property, so the PR
makes nothing worse than core is. A host that followed the README is covered for one
path and believes it is covered for all.

The same gap in two smaller places:

- The V5 migration step adds `/checkout/claim/*` to `web_analytics_exclude_paths`.
  Nothing adds `/checkout/account/*`. The controller marks the request with
  `PhoenixKitWebAnalytics.Plug.skip/1`, so only an analytics version without `skip/1`
  records the path.
- The README's route table lists the claim page and not this one. `AGENTS.md` still
  calls the claim page the one page outside `ShopLayouts.shop_layout/1`; there are two.

**Fix (applied with the merge).** The README's filter drops both paths,
with a paragraph on why this link matters more and on the analytics pattern to add by
hand; the route table has the row; the engineering reference has a paragraph beside the
claim token's; `AGENTS.md` names both link pages (and stays under its size limit). No
migration step is added: a new chain version for one pattern that `skip/1` already
covers is more than the gap is worth.

## What was checked

- **The token.** 32 random bytes; the order keeps a SHA-256, an expiry and a SHA-256 of
  the address it was mailed to. `live?/2` needs an order with no user that is not
  trashed, compares both hashes in constant time, and is asked again under the row lock,
  so a link is used once. A refused link is spent too. The clear value is in the mail
  only.
- **Nothing before the proof.** Under `opt_in` the conversion makes no user for either
  checkbox state (`resolve_guest_checkout/3`), attaches nothing, and the cart keeps its
  session. The account is decided in `redeem/2`, from the order's own email, when the
  link is used.
- **Whose account.** No account: one is created and confirmed. A confirmed one: the
  order is attached and the account not renamed. A stub of guest checkout: confirmed
  through `Auth.confirm_user_from_external_proof/1`, which rotates the password and
  revokes its tokens. A registered unconfirmed account, a service account, a deactivated
  one: nothing. `Auth.may_sign_in?/1` is asked before anything is attached, so no order
  goes to an account the next line cannot sign in.
- **Sign-in is no weaker than core's.** Core's `MagicLinkVerify` signs in on a GET with
  `log_in_user(user, remember_me_params())`. This page signs in the same way, on a POST
  behind the CSRF check, after a GET that only reads, and refuses while
  `magic_link_login_enabled` is off.
- **The browser's own session decides nothing.** A test added with the merge signs another
  user in, uses the link, and finds the order on the account of the order's email and
  the session moved to it.
- **Locks.** The address (an advisory lock), the order's invoices by uuid, then the
  order, which is billing's order. `put_claim/2` and `put_order_metadata/3` take the
  order row alone, so they cannot close a cycle.
- **An order without a user breaks nothing in the shop.** `has_order_access?/3` needs a
  signed-in user before it compares uuids, so two `nil`s never match; the account's
  order page compares with the current user; notifications skip an order with no user;
  the order emails go to the snapshot's address; `recent_checkout_order_uuid/1` needs a
  binary; the order export already reads a missing user as a guest.
- **`always` is as it was, less the rename.** A stub is reused without
  `Auth.create_guest_user/1`, which is what wrote the typed name onto it. A confirmed or
  registered account is still refused with `:email_already_registered`.
- **The limits.** Core charges the address, then the IP, then the site
  (`check_mail_endpoint/4`). `IpAddress.client_address_from_socket/1` answers `nil` for a
  proxied socket without `:x_headers`, not the proxy's address, so a shop behind a proxy
  is not limited as one visitor; the per-IP bucket is then skipped and logged once.
- **The poll.** Only an order with no user that awaits online payment is polled, from a
  connected socket, every 5 s for 15 minutes; a timer is set only by the page itself.
- **Three cases the description names and no test covered**, added with the merge: a
  deactivated account is refused; a company's order, with no person's name on the
  snapshot, still gets its account; the signed-in user above.
- **Translations.** No entry is untranslated or fuzzy in et, de, fr, ru and uk.

## For the release notes

- `shop_guest_account_mode` (`"always"` by default, `"opt_in"`). Under `opt_in` an
  order can have `user_uuid: nil`: host code that assumes an order has a user must not.
- `always`: the confirmation email now goes through core's confirmation-resend limits
  (by default 3 per address and 10 per IP in 5 minutes, 300 per hour for the site). An
  order over the limit stands, and its page says the email did not go.
- The per-IP limit needs the LiveView socket's `:peer_data` (and `:x_headers` behind a
  proxy). Without them it is skipped, with one warning per node.
- The log filter: add `/checkout/account/` (see the finding).
- A guest's email is stored trimmed on the snapshot.

## Deliberately not changed

- **The activity log is written by `GuestAccountClaim.redeem/2`**, not by the
  controller. The conversion logs its own order the same way, and a second caller of
  `redeem/2` is then logged without remembering to.
- **`Events.broadcast_user_confirmed/1` goes out inside the claim's transaction**
  (core's `confirm_user_from_external_proof/1` sends it). If the attach then failed, the
  broadcast would name a confirmation that was rolled back. The attach is three
  `update_all`s on rows already locked.
- **A registration that lands between the lookup and the insert** fails the insert
  inside the transaction, and the `spend/1` after it then raises on the aborted
  transaction: a 500, nothing written, the link still good. It needs a registration of
  that address in the same milliseconds as the click.
- **The claim's hash stays on the order** after the link expires unused. It is a hash of
  a spent secret.
- **The follow-ups the description lists** (a shop template for the mail, a resend, a
  billing function that moves an order to a user).

## Gate

Run on 2026-12-19 against a private database, `PGPOOL=10`.

- **This PR merged onto `main` alone:** `mix compile --warnings-as-errors` clean;
  `mix test`: 6311 tests, 0 failures, 4 excluded.
- **The stack #134 + #135 + #136 with the review fixes:** `mix precommit` clean (compile,
  format, credo, dialyzer); `mix test`: 6370 tests, 0 failures, 4 excluded.
- The 4 excluded tests are `api/gate_test.exs` cases for a host with an older catalogue
  or none (`:old_catalogue`, `:no_catalogue`); the same 4 are excluded on `main`.
- This PR merges onto #134 + #135 with conflicts in the gettext files only.

**Merged on 2026-12-20**, the three PRs in one merge commit on `main`, with the
documentation and the three added tests described above. On the merged `main`:
`mix precommit` clean; `mix test`: 6370 tests, 0 failures, 4 excluded.
