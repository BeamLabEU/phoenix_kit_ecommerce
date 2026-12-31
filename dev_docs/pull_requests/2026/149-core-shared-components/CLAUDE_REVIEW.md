# PR #149: Use core's shared pieces: migration reader and components

- **Author:** mdon
- **State at review:** open, head `c505e3ec`. Folds in #148 (closed).
- **Reviewer:** Claude (Opus 5.6), 2026-12-31
- **Verdict:** merged with the fixes below. It needed core 3.15.0, which is now on
  Hex; the core floor was raised to it with the merge.

## What was checked

- **The migration reader.** Core's `ModuleChain` reads the same marker the same way
  and raises when it cannot read, where the old copy answered 0. No code of this
  module calls the reader at runtime, so the raise reaches only core's update and
  status tasks, which handle it.
- **Prefix rules.** Stricter (lower case, length cap), and the same as core's own
  install, so no installed site has a prefix it now refuses.
- **The value helpers.** Each swapped copy matches the helper that replaced it
  (`presence/1` trims and answers `nil` for a non-string, `blank_to_nil/1` does not).
- **Dialog events.** Every `on_close` event has a handler that takes any payload.
  Dialogs that share an event also share an id, but only one is ever rendered.
- **Translations.** Line references only; no text added or lost.

## Findings

### BUG - MEDIUM: a filter could not be edited on a phone (fixed)

`fit` hides columns when a table is too wide, and the storefront filters table let it
hide Label and Enabled, the page's only controls for a filter. Enabled went first.
Before the PR the table scrolled. Now only Type may go. Test in
`settings_filters_test.exs`.

### IMPROVEMENT - MEDIUM: the import errors table could hide the error (fixed)

Same cause. Only Time may go now, and the cut-off text has a tooltip.

### IMPROVEMENT - MEDIUM: the option dialog had no accessible name (fixed)

It kept its own heading, so the dialog's `aria-labelledby` pointed at nothing. The
heading is now the `:title` slot. Test in `options_settings_test.exs`.

### NITPICK (all fixed)

- Import mapping: a `<label>` inside a `<label>`, which is invalid HTML.
- Carts and categories: the empty state sat in the first column (no `colspan`; older
  than the PR).
- My Orders: the empty state lost its card background.
- `EmptyState` was imported page by page; it is now in `Web, :live_view` with the
  other core components.
- The version tests were tagged `:needs_unreleased_core` and skipped. The tag is gone
  and they run.

### Not changed

- Dialogs without a `max_width` are a little narrower (28rem, was 32rem).
- The import pages still have untranslated English ("new", "updated", "Showing first
  50 of"). Older than the PR.

## Validation

See `dev_docs/reviews/2026-12-31-core-3.15-recheck/CLAUDE_REVIEW.md`. Not checked in a
browser: the dialogs, and which columns `fit` drops at real widths.
