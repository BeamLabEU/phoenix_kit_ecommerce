# Recheck against core 3.15.0

- **Reviewer:** Claude (Opus 5.6), 2026-12-31
- **Scope:** PRs #140 to #147, reviewed earlier against core 3.14.1, and #149 (own
  review in `dev_docs/pull_requests/2026/149-core-shared-components/`).
- **Core floor:** raised to `>= 3.15.0 and < 4.0.0`.

## How

- Read core's 3.15.0 changelog and listed the core modules this one names that changed
  between `v3.14.1` and `v3.15.0`.
- Read the diffs of the rate limiter, country data, the account gate and the checkbox,
  and what was removed from the multilang helpers, number formatter and media selector.
  The other changed modules were covered by the compile and the suite only.
- The PRs' own diffs were not read line by line again.

Core's tax config now ignores the tax keys in `company_info`; the shop does not call it,
so the tax rules of #147 are unaffected.

## Findings

### BUG - MEDIUM: three jobs could not be queued on an older Oban schema (fixed)

`ShipmentTrackingWorker`, `OrderEmailWorker` and `CSVImportWorker` were unique on
`:incomplete`, which includes the `suspended` state. An Oban schema older than version
14 has no such state, so the insert fails: no order email, no import, and the tracking
cron takes the other cron jobs of its minute down with it. Core 3.15.0 fixed the same
in its own workers. The states are now written out, and `unique_states_test.exs`
checks every worker of the package. Not reproduced on an old schema.

### IMPROVEMENT - MEDIUM: the guest link's failure log could hold private data (fixed)

`GuestAccountClaim.send_link/3` (#137) logged the whole error with its trace, which can
carry the buyer's address or the link's token. It now logs the kind of error and where
it happened. Test in `checkout_survives_email_failure_test.exs`.

### A test that core 3.15.0 made wrong (updated)

Core's mailer now answers a throw with an error itself, so the test that expected the
thrown value in the shop's log failed. The checkout behaves as before.

### Two tests waited too little (fixed)

The Shopify sync tests waited 100 ms for their background check and failed at times on
a loaded machine. They now wait up to 5 seconds, and finish as soon as it answers.

### Housekeeping

`comeonin` was left in `mix.lock` unused after the last upgrade and failed
`mix precommit`; removed.

## Validation

On `main` with #149 and the fixes, against core 3.15.0 from Hex:

- `mix precommit`: passed.
- Full suite in four partitions, each on its own database: 6773 tests, 4 excluded,
  1 failure, the 100 ms wait described above. After that fix the two Shopify sync test
  files passed (98 tests); the full suite was not run again.
- Not checked: a browser, a real payment provider, an old Oban schema.
