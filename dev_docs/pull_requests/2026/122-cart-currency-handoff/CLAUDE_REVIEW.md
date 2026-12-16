# PR #122 — Cart follows the request currency; `move_cart_lines/3`; shop half of the cross-domain handoff

**Author:** timujinne · **Merged:** 2026-11-23 (`2ba1e76`, follow-up `a7d45c9`, released in 0.14.0)
**Reviewed:** 2026-12-14 against `main` at `372c7b9` · **Reviewer:** Claude

A late pass over the code as it is at HEAD, after the Codex, Grok and Vibe
reviews and their follow-up, which are not repeated here. One read-only
reviewer read the shop code and core's side of the handoff
(`HandoffController`, `PhoenixKit.Handoff`). Each finding below was checked
against both before it was fixed or written down.

**Verdict:** one bug that only core can fix (documented), one race fixed,
one host-setup trap documented, two nitpicks left as they are.

## BUG - MEDIUM — a guest handoff into a browser signed in on the target lands in a cart that browser cannot see (documented; core's to fix)

For a guest, core's handoff row has `user_uuid: nil`. `do_redeem/2` builds
the hook context with `hook_context(conn, row.user_uuid)` and strips the
target's auth keys from it (`auth_session_keys/0`: `user_token`,
`live_socket_id`), and `land(conn, nil, …)` only redirects. A user already
signed in on the target browser stays signed in, but the shop cannot tell
from what it is handed. `CartHandoff.target_cart/2` then asks
`get_or_create_cart(user_uuid: nil, session_id: S_t)`, which matches only
user-less carts, so it creates or finds a guest cart under the target's shop
session and moves the lines there.

The target's cart page asks `get_or_create_cart(user_uuid: U, session_id:
S_t)`. `find_active_cart/1` returns U's own active cart first and looks at the
session's guest cart only when U has none. Any active cart counts, even an
empty one, and the cart page makes one on every visit.

**Scenario:** signed in on example.com, a guest on example.de (reached from
a search result), three items added there, then the language switch to
example.com. The source cart is emptied and `merged`, and the notice says
"Your cart came with you". U's cart does not show the lines. They reappear
only after U signs out, or signs in again (`merge_guest_cart/2`). Nothing is
lost, but the shopper is told the opposite of what they see.

**Not fixed here.** The shop has no reliable signal. An active cart with
`session_id == S_t` and a user also exists after that user signed out (the
shop session cookie outlives logout by 30 days), so refusing on it would
wrongly refuse a real guest. Putting the lines into that user's cart could
hand a guest's lines to the previous user of a shared browser. The fix is
core's: pass the user currently signed in on the target in the apply context
(distinct from the user about to be signed in), which `target_cart/2` then
uses as `user_uuid`. The limitation is written into the guide's
"Cart currency and handoff" row.

## IMPROVEMENT - MEDIUM — two consumers of one guest cart: the sign-in merge copied stale lines (fixed)

`merge_guest_cart/2` read the guest and user carts without a lock and copied
`guest.items` from that read, then wrote `merged` from the stale struct. The
PR made the handoff a second consumer of the same guest cart. A handoff that
emptied the cart and marked it `merged` while the same person signed in on
the source left the lines in both carts, so they could be bought twice. Two
sign-ins of one browser at once did the same, doubling every quantity.

**Fix:** `do_merge_guest_cart_items/2` locks both cart rows in uuid order
(as `CartMove` does), reloads the guest's lines under the lock, copies
nothing from a guest cart that is no longer active, and refuses a user cart
that stopped being active. The identity advisory lock is still not taken, as
AGENTS.md says. Row locks only, in the same order as `CartMove`'s, so there
is no cycle with it. The new `cart_merge_race_test.exs` pins both cases on
committed data. A handoff holds the guest row while the merge waits for it,
and two sign-ins run at once. Both tests fail without the fix: the first
copies the taken lines, the second doubles them.

The adopt branch (`{guest, nil}`: no user cart yet) is unchanged. Against a
cart the handoff already merged, it sets `user_uuid` on a cart that stays
`merged`, which makes no active cart and copies nothing.

## IMPROVEMENT - MEDIUM — a host that sets the request currency only in a plug makes every cart mount move the cart twice (documented)

The request currency is process state, and neither core nor billing sets it
in a LiveView. Billing's doc says to set it in "a Plug/`on_mount` hook". With
a plug alone, the dead mount of the cart or checkout page moves the cart into
the domain's currency. The connected mount sees no request currency, resolves
to the base, and moves it back. That is two locked rewrites, two broadcasts
and two rate re-freezes per page view, and on checkout the stored carrier
quote is dropped twice. Before the PR the same mistake only displayed the
wrong currency. Now it writes.

The code cannot tell this host from one whose base-currency domain sets no
request currency on purpose, so there is no guard to add. The guide's
"Cart currency and handoff" row now says a host with a currency per domain
sets it in a plug and in an `on_mount` hook
(`:extra_live_session_on_mount`), and what happens if it does not.

## NITPICKS (not changed)

- **`:no_base_price` is logged at warning on every mount** of the cart and
  checkout pages for a cart holding a line from before `base_unit_price`.
  Such carts are old and few, and the doc already says it is logged. Not
  worth a per-cart memo.
- **The joiner and ellipsis of the "came with you" notice** (`", "`, `" …"`)
  are not translated. The names they join are in the source cart's language
  anyway. Cosmetic.

## Checked, fine

- **Lock order in `CartMove`.** User keys sorted, then session keys sorted,
  then both cart rows `FOR UPDATE` in uuid order, with lines read after the
  lock. `add_to_cart` then locks product rows (the documented cart-then-product
  order); lines go in product-uuid order and `deadlock_detected` answers
  `:busy`.
- **Ownership is checked again under the lock.** `guest_source: true` checks
  the source is active, user-less, not `api:` and not empty. The target's
  active status is checked too. The claim checks the `api:` cart's
  `session_id` under its row lock in the same transaction.
- **Replay.** The payload is only `%{"cart_uuid"}`, built on the server from a
  verified cookie or session. Core's token is single-use and tied to the
  nonce. A replay into the same target moves nothing, and one into a minted
  target answers `:cart_not_active`.
- **Never raises.** `snapshot/1` and `apply_payload/2` rescue and catch
  exits. A malformed context or payload answers nil or `{:ok, %{moved: 0,
  skipped: []}}`. A cart made under a minted id is deleted when nothing moved.
- **Rounding.** `redenominate_cart/2` re-derives `unit_price` from
  `base_unit_price` with the target currency's rules. Snapshot flags
  (price-on-request, the selection snapshot, pay-on-delivery shipping)
  survive a change of currency, since only the money fields are rewritten.
- **Checkout race.** `convert_cart_to_order` reloads the cart after its atomic
  status flip, so an order never mixes two currencies.

## Validation

`mix precommit` and the full `mix test` suite — see the commit.
