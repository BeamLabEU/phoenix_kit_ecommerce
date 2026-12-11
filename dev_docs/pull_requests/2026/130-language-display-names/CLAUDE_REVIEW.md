# PR #130 — Use core's language display names in the shop's language menus

- **Author:** Max Don (mdon)
- **State:** open at review time, head `37f905c`
- **Reviewer:** Claude, 2026-12-11, merged onto `main` at `c9d4442` in a scratch worktree

**Verdict:** safe to merge. No bug. One change in it has no effect on the page.

## What was checked

- **It does not wait for a core release.** `Languages.display_name/2` is in no released
  core: it comes from BeamLabEU/phoenix_kit#1105, open on 2026-12-11. Locked core
  3.11.0 lacks it. The PR detects the function at run time and calls it through
  `apply/3`, so on 3.11.0 the menus keep today's names.
- **Both cores were run.** The PR's tests and the new page tests pass on Hex core
  3.11.0 and on a core with #1105, where `LanguageNames.available?/0` is true.
- **The contract matches core's.** `display_name/2` takes a `%Language{}` or a map,
  accepts `:alongside` as a list of either, and reads only cached settings, so the
  one call per tab adds no query.
- **No menu was missed.** `lang.name` was read in three places and all three moved.
  The import page and the sweep settings list language codes, not names.
- **The gettext commit is references only.** No `msgid` or `msgstr` changes, and
  `mix gettext.extract --check-up-to-date` passes on the merge.

## Findings

### IMPROVEMENT - MEDIUM — the product preview switcher never shows the name

`ProductDetail.get_available_languages/0` now takes its `name` from core, but the
template renders only the flag and the base code (`lang.base`), as it did before. The
description's claim about the preview switcher is therefore not true: nothing on
that page changes. The unused name also hides an older problem, two variants of one
language are both "EN" there and differ only by flag.

**Fix (prepared):** the button carries the name as its `title`.

### IMPROVEMENT - MEDIUM — no test covers the new-core branch of `tab_name/3` or any of the three pages

The tests cover `LanguageNames` with stand-in modules and `tab_name/3` with
`core_names?` false. Nothing calls it with true, and no page is rendered, which is how
the finding above went unnoticed.

**Fix (prepared):** `tab_name/3` cases with `core_names?` true, and
`web/language_names_pages_test.exs`, which renders the preview switcher, the order-email
menu and the product form's tabs. It passes on either core.

### NITPICK — the guide's file map lacks `language_names.ex`

**Fix (prepared):** one line added to the engineering reference.

## Deliberately not changed

- **On a core without #1105, two variants of a language share one tab label.** `en-US`
  and `en-GB` are both "English" in the translation tabs. That rule predates the PR,
  the PR keeps it on purpose and pins it in a test, and the new core removes it.
- **The fallback has no removal note.** When the core floor in `mix.exs` reaches the
  release that ships `display_name/2`, `LanguageNames` and the tabs' own rule
  (`format_display_name/2`) can go.

## Gate

On the merge with the prepared fixes: `mix precommit` clean, `mix test` 5973 tests, 0
failures, 4 excluded (locked core 3.11.0). On the core with #1105 only the
language-name tests were run: 13 tests, 0 failures.
