# PR #144: Fix labels that do not wrap and rows that run off a phone screen in the shop admin

- **Author:** timujinne
- **State at review:** open, head `70f82ca1`
- **Reviewer:** Claude (Opus 5.6), 2026-12-29
- **Verdict:** ready to merge. No bugs found; one nitpick, settled on `main` after the merge.

## What was checked

- **Only classes and markup change.** No event name, `for`, `aria-describedby`,
  form field name or string is touched.
- **`wrap_label` exists where it is used.** Core 3.14.1, the minimum this module
  requires, declares it on `input`, `select` and `textarea`. The PR does not use
  it on `<.decimal_input>`, which lacks it.
- **No long label was missed.** A scan of every `label`, `div` and `p` with
  daisyUI's `label` class and a literal text over 25 characters found one without
  `whitespace-normal` ("Separate warehouse lines by product options" in the shop
  settings), and its inner span already wraps.
- **The source test is not vacuous.** It pins the number of labels per text, so a
  renamed or removed text fails instead of passing on an empty list.

## Findings

### NITPICK: gettext line references go stale

The PR shifts lines in templates, so `mix gettext.extract --check-up-to-date`
fails on the combined tree with #145. References only: 0 messages added, removed
or reworded. Refreshed on `main` after the merge.

## Validation

See the review of #145: both PRs were validated together, merged onto `main` at
`6ccb5869`. Not checked: a browser.
