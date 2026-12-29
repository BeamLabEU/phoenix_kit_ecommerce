# PR #143: Show how far a listed pickup point is

- **Author:** timujinne
- **State at review:** open, head `07cabb9b` (contains `main` at `c9f36847`)
- **Reviewer:** Claude (Opus 5.6), 2026-12-29
- **Verdict:** ready to merge. No bugs found, no changes needed; two nitpicks on record.

## What was checked

- **Nothing stores the distance.** `PickupPoint.to_map/1` drops it, and
  `Destination.to_map/1` reaches the point through `Codec.dump/1`, which calls
  that `to_map/1`. `from_map/1` builds the struct without it.
- **It does not change a quote.** `Shipping.request_hash/1` refers to the point
  by id only, so a point picked from a list with distances hashes the same as
  the one read back from the cart.
- **No comparison sees it.** The one whole-destination comparison
  (`suggestion_current?/3`) compares two destinations read from stored carts,
  and re-checking a shipment's point compares ids.
- **A provider's bad value does not break the page.** `format_distance/1`
  accepts any term and checks the range before the division, so a huge integer
  does not raise. Both lists leave the element out when there is no text.
- **Gettext.** `Web.Helpers` now declares the module's backend, the catalogues
  are up to date with the source, and both strings are translated in de, et,
  fr, ru and uk with the placeholder kept.
- **Docs.** The struct and the provider contract name the two lists that show
  the distance, and say that the drop-off point setting does not.

## Findings

### NITPICK: the text is formatted twice per point

Both templates call `format_distance/1` in `:if` and again in the body. The cost
is a gettext lookup on a capped list. Not changed: a component for one
line in two places would be more code than it saves.

### NITPICK: the type is narrower than what is accepted

`distance_m` is typed `non_neg_integer() | nil`, while `format_distance/1` also
shows a float. Not changed: the type is the contract for adapters, the
tolerance is for their mistakes.

## Validation

On `07cabb9b`:

- `mix precommit`: passed (credo clean; dialyzer has no errors outside the
  ignore file).
- Full suite, in four partitions on fresh databases: 6622 tests, 0 failures,
  4 excluded.

Not checked: a browser, a live carrier, and the translations by a native
speaker.
