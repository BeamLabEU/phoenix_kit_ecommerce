# PR #137 — Give every guest their account through the claim link

- **Author:** timujinne
- **State:** open at review time, head `128c10d`, merged on 2026-12-22
- **Reviewer:** Claude, 2026-12-22, read as `main...128c10d` and run merged onto `main`
  at `9d0d40f` in a scratch worktree, stacked with #138

**Verdict:** safe to merge, preferably together with #138 (see the first finding). No
bug found: no guest path makes, confirms, attaches or signs in to an account before the
link is used.

## Findings

### IMPROVEMENT - MEDIUM — alone, this PR takes the last way to sign in off the checkout

The "Account already exists" card held the only link from the checkout to
`/users/log-in`. The card goes, and rightly: refusing an address told the typist that an
account holds it. After this PR no link to the log-in page is left in `checkout_page.ex`
(the one other use under `web/` is the dead-link redirect of `OrderAccountController`).

A returning customer who forgot to sign in used to be stopped and sent to log in. Now
their order is placed with no account, and it joins the account only if they use the
mailed link within its lifetime (15 minutes by default, no resend). With sign-in links
off or registration closed there is no link at all, and the order never joins the
account.

The engineering reference still says, in the **OAuth** part of the "Guest accounts" row,
that "the checkout already links to that page with `return_to=/checkout`". That is no
longer true with this PR alone.

**Fix:** none needed here if #138 goes in with it. #138 draws a password log-in link for
every guest on the first step, on any core version, and rewrites that sentence. If this
PR is released alone, add the link beside the guest notice and correct the sentence.

### NITPICK — an orphan bullet in the `convert_cart_to_order/2` docs

`- Order remains in "pending" status` belonged to the list of what the conversion does.
The rewritten text above it now ends in a paragraph, so the bullet hangs under the
sentence about the account link. Move it under `- Cart marked as "converted"`. Tried in
the scratch worktree and applied with the merge.

## What was checked

- **The conversion.** `resolve_guest_checkout/2` only validates the typed address and
  returns no user, for every mode. `Auth.create_guest_user/1` is called from
  `GuestAccountClaim` alone.
- **The mode and the switch are separate now.** `guest_account_outcome/3` takes
  `guest_account_link_available?/0`; the context and the checkout page pass the same
  value, so the notice cannot promise a link the conversion does not send.
- **Old accounts.** `guest_checkout_account?/1` still asks for an order marked
  `metadata["guest_checkout"]`. New orders no longer carry the mark, and need none: an
  account made by the link is confirmed at once, so it never reaches that test.
- **The order export.** `guest?/1` counts an order with no user as a guest, so a new
  guest order is still `"guest"`. Once claimed it becomes `"user"`, with the revision
  bumped, which is what an external system should see.
- **The placing session.** A guest's cart now keeps its `session_id`; the order still
  takes it from the locked cart, so the confirmation page opens under `:strict`.
- **The confirmation page.** Old `"confirm"` orders and orders with no stamp show no
  account card. Every guest order awaiting online payment is now polled (every 5 s, 15
  minutes at most), which only `opt_in` orders were before.
- **Removed errors.** No reference to `:email_already_registered` or
  `:email_exists_confirmed` is left in `lib/`.

## For the release notes

The PR's own "Notes for the release notes" are complete. The three a host must act on:

- `always` no longer gives every guest an account. With sign-in links off or
  registration closed it gives none.
- The log filter for `/checkout/account/` is needed in every shop now.
- Every guest order draws on `magic_link_global_limit` (300 an hour per node), shared
  with ordinary sign-in links.

## Gate

Run on 2026-12-22 against private databases, on `main` + #137 + #138 with the conflicts
resolved and the docs bullet of #137's review moved. Neither PR was run alone.

- Format, `compile --force --warnings-as-errors`, `credo --strict`, `gettext.extract
  --check-up-to-date` and dialyzer: clean.
- Full suite on Hex core 3.13.0, in three partitions: 6388 tests, 0 failures, 4 excluded.
- The sign-in, guest-account and single-language-links files against core's `main`
  (`558244582`, which has `PhoenixKit.SignInOptions`): 154 tests, 0 failures. The full
  suite was not run on that core.
- Not checked: a browser, and real passkey, OAuth, QR or magic-link round trips.
