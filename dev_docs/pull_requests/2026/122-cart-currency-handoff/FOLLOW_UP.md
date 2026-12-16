# PR #122 follow-up

- The findings in `CODEX_REVIEW.md` and `VIBE_REVIEW.md` were fixed on main
  before this pass (`a7d45c9`, `f93c374`, `2463131`): locked-row rebase
  multiplier, selection resolved by format, first-visit cookie without a
  forced `secure` flag, `@impl` only when the installed core lists the
  callback, cookie verification through `Plug.Crypto.verify/4`.
- **BUG - MEDIUM** — `CartMove` capped every move, including a storefront
  handoff, at the cart API quantity (99). The default ceiling is now the cart
  line's own (`CartItem.max_quantity/0`). Only the claim merge passes the API
  cap. Regression tests cover a quantity above 99 on `move_cart_lines/3` and
  on `handoff_apply/2`.

## Claude review (2026-12-14)

- **BUG - MEDIUM (open, core)** — A guest handoff into a browser signed in on
  the target lands in a guest cart that browser's user does not see. The shop
  cannot see the target's signed-in user, because core strips the auth keys
  from the hook context. Documented in the guide's "Cart currency and handoff"
  row. The fix is for core to pass the target's current user in the apply
  context.
- **IMPROVEMENT - MEDIUM** — `merge_guest_cart/2` locks both cart rows and
  reloads the guest's lines under the lock, so a cart a handoff or a second
  sign-in emptied is not copied again. `cart_merge_race_test.exs` pins both
  cases. Both fail without the fix.
- **IMPROVEMENT - MEDIUM** — The guide says a host with a currency per domain
  sets the request currency in an `on_mount` hook as well as in a plug.
- **NITPICKS** — Left as they are; see `CLAUDE_REVIEW.md`.
