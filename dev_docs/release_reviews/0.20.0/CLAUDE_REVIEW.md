# 0.20.0 release review

- **Reviewer:** Claude (Opus 5.6), 2026-12-28
- **Range:** `0.19.0..e81852e` (Hex 0.19.0, 2026-12-20, to `main` with PR #140 merged)
- **Method:** one reviewer read the whole `lib/` diff, after the per-PR reviews of #137–#140
  (`dev_docs/pull_requests/2026/137-…` to `140-…`), looking for what they could miss: siblings
  of a fixed bug, what the new core floor makes unreachable, documentation, release notes.
- **Verdict:** ready for the second review. One bug found and fixed. Not published, not tagged.

## Findings

### BUG - MEDIUM — the import wizard still collapsed non-Latin option names (fixed)

#140 gave `ProductTransformer` distinct keys for option names that strip to nothing, but the
option mapping step had its own copy of the old rule (`Web.Imports.normalize_slot_key/1`).

**Scenario:** a Shopify CSV with the options `Цвет` and `Размер`, both mapped to global options.
Both were proposed the slot key `""`, so the second option's values replaced the first's in
`_option_values`, and both slots pointed at that one list.

**Fix:** the wizard takes its keys from `ProductTransformer.option_keys/1`; the copy is gone.
Latin names keep their keys. Test: `imports_slot_keys_test.exs`.

### IMPROVEMENT - MEDIUM — fallbacks for a core the package no longer takes (removed)

#137–#139 were written for a 3.13 floor. `7350f33` raised it to 3.14.1, which has both the email
proof record and `PhoenixKit.SignInOptions`, so the guards could not run. One of them was the
weaker rule: "no proof record: give the order to any confirmed account", still reachable through
`config :phoenix_kit_ecommerce, :core_email_proof, false`. That key and `:core_credential_reset`
were never released, so they go now, before they are public.

**Removed:** `CoreEmailProof.available?/0` and `reset_available?/0`, the `apply/3` calls,
`CheckoutSignIn.available?/0` and `any?/1`, three dialyzer ignores, the disabled state of the
settings checkbox with its text, and the tests of those branches. The guard for billing's
`assign_order_user/3` stays: no billing release on Hex has it.

### NITPICK — documentation behind the code (fixed)

- The README's install line said `~> 0.18`.
- The guide still named the 3.13.0 floor and `jason`, and described the removed fallbacks.
- `mix.exs` named a 3.12 function as the newest API called.

### NITPICK — a test that raced the picker's own quote (fixed)

`shipping_estimates_test.exs:974` required the loading state, although the test's later lines
allow for the picker's fresh quote arriving first. It failed once in a full run and once in six
runs of the file. It accepts either now; 12 runs of the file pass.

## Left open, for the second reviewer

- **Open carts with a price-on-request line** added before the upgrade keep the hidden price
  (#140 review). It is in the upgrade notes. No code rewrites stored lines.
- **An order email with an unknown outcome is not retried.** Core answers
  `{:delivery_exception, _}` both when the server stopped answering and when the adapter raised
  before sending (a broken mailer configuration), so in the second case the buyer gets no email
  and only an error line in the log says so. Core treats its own emails the same way.
- **`shop_attach_guest_orders` is on by default**, and so is the changed meaning of `"always"`.
  Both are in the upgrade notes; whether the first should be opt-in is the maintainer's call.
- The new ids that reset a settings switch after a failed save were not checked in a browser.

## Validation

- `mix precommit` passes.
- Full suite on a private database with `PGPOOL=10`: 6521 tests, 0 failures, 6 excluded (before
  the changes: 6524, 0 failures, 6 excluded).
- The guest account, attach, claim page, online payment, order email and checkout tests against
  the `phoenix_kit_billing` checkout, which has `assign_order_user/3`: 411 tests, 0 failures,
  none excluded.
- Every locale is fully translated, no fuzzy entries.
- Lock refreshed: catalogue 0.54.0. Everything else was at its latest release.

## Follow-up, 2026-12-28: after the second review

`VIBE_REVIEW.md` and its fix `f67e44b` were read and checked. The bug it found is real, and its
fix is right for options that all have a mapping. One case was left:

### BUG - MEDIUM — an unmapped option could take a mapped option's slot key (fixed)

The importer used the mapping's slot key for a mapped option and its own derived key for the
rest, without comparing the two.

**Scenario:** a CSV with `颜色` and `尺寸`, where the mapping step gave `颜色` the key `option2` and
only `颜色` is mapped. `尺寸`, second in the product, derived `option2` as well. The size option was
lost and its price modifiers were stored under the colour. Reproduced before the fix.

**Fix:** derived keys skip the slot keys in use. Options without a mapping, and mapped ones, keep
their keys when nothing collides. Test in `imports_slot_keys_test.exs`.

The findings the second review lists as older than this release (Shopify API sync slugs, duplicate
slot keys typed by an admin, automatic keys for non-Latin labels) stay open for a later one.

Validation: `mix precommit` passes; full suite in six partitions, 6523 tests, 0 failures, 6 excluded.
