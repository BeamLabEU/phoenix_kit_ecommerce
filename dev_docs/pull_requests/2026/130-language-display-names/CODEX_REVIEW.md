# PR #130 and the 0.18.0 release candidate

Reviewed on 2026-12-12 from tag `0.17.0` through `a5f545c`. The release
includes the removal of the compatibility layer after PR #130. Core 3.12.0
provides `Languages.display_name/2` and all six callbacks now marked `@impl`.

## BUG - MEDIUM — single-language product preview

With multilingual mode off, the button submitted the correct content code
but always showed a US flag and English label. A French shop reproduced the
problem. The preview now uses the primary locale for the name and flag,
retains the content code for the event, and exposes the full label and
selection state to assistive technology. Tests cover both region policies
and check the complete text of the email menu and the French tab.

## BUG - MEDIUM — Shopify section events

The new load event required a field even when the payload omitted it.
Converting a field with `String.to_existing_atom/1` also accepted unrelated
atoms such as `uuid`, so an unknown section could clear a pending confirmation.
The handler now looks up only the declared sections. The LiveView test
checks that invalid fields preserve the dialog and a real button closes it.

## Other findings in the release check

- **BUG - MEDIUM** — Unordered cart preloads let the second product's
  recommendations take all four places in the cross-sell block. Preloads
  now follow the public cart's timestamp and UUID order. The regression
  test sets the timestamps independently of physical row order.
- **BUG - MEDIUM** — The admin cart status selector lacked a form. A
  LiveView test now changes and clears it while keeping a search active.
  The page also skips the redundant unfiltered read at mount.
- **IMPROVEMENT - MEDIUM** — Forms that recover input have stable IDs.
  URL-backed filters and immediate label writes skip replay on reconnect.
  The test harness reuses compiled support modules. Log tests disable
  logger colors locally so terminal escapes cannot distort the measurements.
- **NITPICK** — Updated queue, Warehouse and Shopify instructions and the
  engineering guide. Gettext changes only move source references.

## Verification

- `mix test --warnings-as-errors --seed 73760` reported 5,970 tests, zero
  failures and four exclusions (two analytics, one old Catalogue and one
  missing Catalogue). The final Shopify change also passed all 107 tests
  in the Shopify sync LiveView suites.
- `mix precommit`, `mix docs --warnings-as-errors` and
  `mix gettext.extract --check-up-to-date` passed. No Dialyzer suppressions
  were added.
- The local Hex archive contained 277 files, each matching its source.
  A production host loaded the unpacked package on core 3.12.0 with
  billing 0.31.0 and 0.25.0, without AI, Catalogue, Entities or Warehouse.
  The missing Catalogue check returned `catalogue_missing` as expected.
