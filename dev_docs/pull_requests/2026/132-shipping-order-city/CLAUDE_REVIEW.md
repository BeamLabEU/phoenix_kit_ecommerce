# PR #132 — Add the city of the order: a Deliver to field above the shipping methods

- **Author:** timujinne
- **State:** open at review time, head `b195264`; stacked on #131, and #133 contains
  its commits
- **Reviewer:** Claude, 2026-12-16, read as `af23dd8...b195264` and run as the whole
  stack (`d9f892e`) merged onto `main` at `c0bbdf0` in a scratch worktree

**Verdict:** merge with the fix below (applied with the merge). One bug: a place picked while the field
shows the billing city replaces that city with the provider's spelling, and the next
method loses the billing address. The rest holds.

## Findings

### BUG - MEDIUM — a place picked under the billing city makes the provider's spelling the city of the order

The field shows the billing city when the shopper typed none, but that city is never
stored: `cart_shipping_city/1` is `nil`. `remember_destination_origin/4` compares a
picked place only with the stored city, so with none stored it takes the provider's
name as the city of the order, whatever the field showed.

The rule the PR adds for a typed city ("Pärnu linn" picked under "Pärnu" keeps
"Pärnu", so other providers keep searching by it) therefore does not apply to the
city most shoppers have, the one they never retype.

**Scenario:** billing city "Pärnu", nothing typed in "Deliver to". Carrier A names
the town "Pärnu linn". It is not the same name, so A's answer is not chosen
automatically, and the shopper clicks it. The city of the order is now "Pärnu linn".
They switch to carrier B's courier method:

- `DestinationSuggestion.with_city(billing, "Pärnu linn")` no longer finds the billing
  city in it and answers the city alone, so B's address form comes up without the
  billing street, house and postcode;
- B is searched by "Pärnu linn", and is chosen automatically only if B uses exactly
  that name.

On `main` the same switch offers B the billing city and the whole billing address.
Reproduced at both levels: `pick_shipping_destination/2` with a point in "Pärnu linn"
leaves `cart_shipping_city/1` at "Pärnu linn", and `with_city/2` then drops the
street.

**Fix (applied with the merge of the stack):** `pick_shipping_destination/3` takes `shown_city:`, the city the
page shows for the order, which the picker reads from the suggestion it already holds.
With no city stored, a place that names the shown city (`names_city?/2`) stores that
spelling; any other place stores the provider's name, as before. A stored city still
wins over the shown one. Tests: three in `shipping_city_test.exs` (the shown spelling
is kept, another city or a `shown_city` that is no city changes nothing, the typed
city wins) and one in `deliver_to_test.exs` that walks the scenario above through the
checkout with two providers. The page test fails without the fix (`"Springfield town"`
where `"Springfield"` is expected). The guide's row is updated.

### NITPICK — `names_city?/2` also takes a neighbouring municipality for the city

The description says the rule "fails closed (a missed match, never a wrong city)".
"More whitespace-separated words after the city" also matches names that are another
place: "Tartu vald" (the parish around Tartu) names "Tartu", as "Rakvere vald" names
"Rakvere".

The effect is small, because the automatic choice does not use this rule: it needs
`same_city?/2`, the exact name. What the looser rule decides is which spelling a pick
keeps, whether a place on the cart survives a typed city, and the guard on a
suggestion made for an older city.

**Not changed.** Telling "linn" from "vald" needs a list of words per language, and a
wrong guess there costs only a spelling. The sentence in the description is the part
that is wrong.

## What was checked

- **A place cannot reach another provider's method.** `same_shipping_services?/2` is
  false without a known previous method, and `store_shipping_destination/3` refuses a
  `:pick` as `:stale` when the locked row's country, method or stored service differs
  from the picker's cart. The picker makes one save per event, and the broadcast of
  its own save reaches the page before the next client event, so a locality followed
  by a point is not refused as stale.
- **The cart API cannot lose a destination to the new rule.** `shop.set_shipping` only
  sets the method. No caller in `lib/` stores a destination before a method exists.
- **`set_cart_shipping_country/2` keeps its shape.** It still answers `{:ok, cart}` or
  `{:error, changeset}`, now with the row's metadata instead of the caller's. Both
  callers (`apply_billing_country/2`, `maybe_write_shipping_country/2`) match on that.
  It takes the cart row lock where the bare `UPDATE` took it before, so the lock order
  of the conversion is unchanged.
- **The field's events are safe to push.** Both pages always hold `:shipping_city`
  once mounted. A payload without a text, a hidden field and another checkout step
  change nothing. A text over 256 bytes is cut on a character boundary before it is
  kept.
- **A cleared field writes nothing when no city was stored**, and the field then shows
  the place's city or the billing city again.
- **The field asks no carrier.** `set_cart_shipping_city/2` is one locked transaction.
  The city is not part of an estimate's request, so typing a city asks no row again
  (only a `:locality`-scoped selected row, whose locality changed).
- **Translations.** The four new `msgid`s are translated in et, de, fr, ru and uk, and no
  entry is fuzzy.

## For the release notes

`set_cart_shipping/3` no longer keeps a destination stored while the cart had no
method. The description says so under "Behaviour change". A host that calls
`set_cart_shipping_destination/2` first and `set_cart_shipping/3` second gets no
error and no destination, so it belongs in the CHANGELOG entry of the release.

## Deliberately not changed

- **A stale picker save in a double click.** The first save of a place also stores the
  service in effect. A second click handled before the page's own broadcast would be
  refused as stale and told to reload. It needs two clicks already queued on the
  server, and the recheck that follows puts it right.
- **`set_cart_shipping_country/2` announces nothing.** Listed in the description: a
  second tab hears of a new country only through another write.

## Gate

On the stack merged onto `main` (`c0bbdf0`): `mix test` 6242 tests, 0 failures, 4
excluded. With the fixes of the three reviews: see #133's review.
