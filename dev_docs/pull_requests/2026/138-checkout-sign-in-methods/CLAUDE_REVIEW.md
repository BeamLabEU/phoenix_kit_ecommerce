# PR #138 — Offer the site's sign-in methods at checkout

- **Author:** timujinne
- **State:** open at review time, head `e4c7263`, merged on 2026-12-22
- **Reviewer:** Claude, 2026-12-22, read as `main...e4c7263` and run merged onto `main`
  at `9d0d40f` in a scratch worktree, stacked on #137

**Verdict:** safe to merge. No bug found. It can go in before core's next release: on
core 3.13.0 it draws the password link and nothing else.

## Findings

### NITPICK — the description's merge condition is out of date

It says the PR stays a draft until core #1113 is released and the core requirement is
raised. Core #1113 was merged on 2026-12-21 and is not on Hex yet (latest: 3.13.0). The
PR is no longer a draft and does not raise the floor. That is fine, because
`CheckoutSignIn.available?/0` guards every call to the new modules. The full grid
appears on a host once it runs a core that has them.

**Follow-up:** when the core floor includes `PhoenixKit.SignInOptions`, remove
`available?/0`, its `nil` branches, the older-core test and the three
`.dialyzer_ignore.exs` entries. The code comment says so.

### NITPICK — conflicts with #137

The stack conflicts in the "Guest accounts" row of the engineering reference and in the
gettext files, nowhere else. For the row: take #137's text with this PR's "OAuth and the
other sign-in methods" passage, then this PR's new row. For gettext: take #137's files,
run `mix gettext.extract && mix gettext.merge priv/gettext --no-fuzzy`, and carry over
the three translations in et, ru, uk, de and fr.

## What was checked

- **Against core's merged code**, not only the worktree the PR names: `for_page/2`,
  `any?/1` and the component's `options`, `return_to` and `id` attributes are as called.
- **Where the options are read.** `for_page/2` runs in the mount, the only place core
  can read the visitor's address, which the passkey limit is keyed on. Core itself also
  offers nothing to a signed-in scope.
- **Passkey.** Core's LiveComponent and its hook address each other
  (`pushEventTo(this.el)`), so the checkout needs no handler. The hook is in core's
  bundle, under a new name, so a tab with an old bundle sends the page nothing.
- **`return_to`** is built from the shop's own path in the page's language and never
  from the request.
- **The cart.** Core's `log_in_user` merges the session's cart, from the session or the
  signed cookie, for every method.
- **The step condition.** Every guest starts on `:payment` or `:billing`, so every guest
  sees the block before typing an address.
- **The test hook** now also sets core's Gettext locale, as core's own hook does; it
  hides nothing.

## Deliberately not changed

- **What a guest typed is lost when they leave to sign in.** The block sits above the
  form, and keeping the input would store personal data in a new place. The PR says so.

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
