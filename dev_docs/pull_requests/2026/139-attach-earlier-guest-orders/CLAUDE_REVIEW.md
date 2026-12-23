# PR #139 — Give a proven account its earlier guest orders

- **Author:** timujinne
- **State:** open at review time, head `c007ec1`
- **Reviewer:** Claude, 2026-12-23, read as `main...c007ec1` and run merged onto `main`
  at `8faf1c4` in a scratch worktree

**Verdict:** safe to merge, with the small fix below. No way was found to give an order to
an account that somebody besides the holder of the address can enter.

Core #1115, which the feature needs, is merged into core `main` but the locked Hex core
(3.13.0) does not have it: until a core release carries it, the setting reads as off and
the claim link behaves as after #137. Billing #78 is still open and optional.

## Findings

### BUG - MEDIUM — an ended session hides the password reset on the card

`OrderAccountController.reset_first/3` passes
`signed_in?: not is_nil(get_session(conn, :user_token))`. The cookie outlives the session
it names (expired, or ended on another device). Such a buyer is signed in nowhere, yet the
card tells them to sign out first and leaves out "Reset the password by email", the main
way on. The page has no sign-out of its own.

**Fix:** ask core for the user of the token, as `signed_in_as?/2` in the same file already
does. Tried on the merged tree; the new test fails without it. **Not applied to `main`**,
because the code it changes is only in the PR:

```diff
diff --git a/lib/phoenix_kit_ecommerce/web/order_account_controller.ex b/lib/phoenix_kit_ecommerce/web/order_account_controller.ex
index afcc075..8b2c021 100644
--- a/lib/phoenix_kit_ecommerce/web/order_account_controller.ex
+++ b/lib/phoenix_kit_ecommerce/web/order_account_controller.ex
@@ -184,7 +184,7 @@ defmodule PhoenixKitEcommerce.Web.OrderAccountController do
           action: GuestAccountClaim.path(order_uuid, token),
           reset_offer: GuestAccountClaim.reset_offer(order),
           attach_on?: PhoenixKitEcommerce.attach_guest_orders?(),
-          signed_in?: not is_nil(get_session(conn, :user_token)),
+          signed_in?: not is_nil(signed_in_user(conn)),
           reset_path: Routes.path("/users/reset-password"),
           shop_path: Routes.path("/shop"),
           page_title: gettext("Reset the password to add this order")
@@ -195,12 +195,14 @@ defmodule PhoenixKitEcommerce.Web.OrderAccountController do
     end
   end
 
-  defp signed_in_as?(conn, user_uuid) do
-    with token when is_binary(token) <- get_session(conn, :user_token),
-         %{uuid: ^user_uuid} <- Auth.get_user_by_session_token(token) do
-      true
-    else
-      _ -> false
+  defp signed_in_as?(conn, user_uuid), do: match?(%{uuid: ^user_uuid}, signed_in_user(conn))
+
+  # Read from the token, not from its presence: the cookie outlives a session
+  # that has ended.
+  defp signed_in_user(conn) do
+    case get_session(conn, :user_token) do
+      token when is_binary(token) -> Auth.get_user_by_session_token(token)
+      _none -> nil
     end
   end
 
diff --git a/test/phoenix_kit_ecommerce/web/order_account_controller_test.exs b/test/phoenix_kit_ecommerce/web/order_account_controller_test.exs
index 14969e1..292675b 100644
--- a/test/phoenix_kit_ecommerce/web/order_account_controller_test.exs
+++ b/test/phoenix_kit_ecommerce/web/order_account_controller_test.exs
@@ -230,6 +230,19 @@ defmodule PhoenixKitEcommerce.Web.OrderAccountControllerTest do
     assert signed_in =~ "Sign out first"
     refute signed_in =~ ~s(id="order-account-reset-password")
 
+    # A session that has ended signs nobody in: the reset page takes them.
+    ended_token = Auth.generate_user_session_token(user)
+    Auth.delete_user_session_token(ended_token)
+
+    ended =
+      build_conn()
+      |> Plug.Test.init_test_session(%{user_token: ended_token})
+      |> post(path)
+      |> html_response(200)
+
+    refute ended =~ "Sign out first"
+    assert ended =~ ~s(id="order-account-reset-password")
+
     # With attaching off, only the link brings the order.
     Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")
 
```

### NITPICK — a crafted POST gets the reset card for any good link

`reset_credentials=true` without `confirm=true` renders the card without looking at the
account, so it can say "somebody besides you may be able to sign in" of an address with no
account. The form's checkbox is `required`, so a browser does not send this, only the
holder of the link's token can, and nothing is written. Left as it is.

### NITPICK — a failing order can hold back the ones after the first 100

`GuestOrderAttach.run/2` answers `{:error, :attach_failed}` when any order of the batch
fails, also when more are waiting. If the same order fails on all five attempts, orders
beyond the batches those attempts reached wait for the next proof. It needs more than 100
guest orders on one address and a lasting failure. Left as it is.

## What was checked

- **The proof, against core `main`.** `email_proven?/2` with its defaults asks for a
  confirmed account, the current address and the exclusive mark, and leaves out the
  confirmation link. It is asked in the job and again under the order's locks.
- **Billing #78 inside the claim's transaction.** `assign_order_user/3` returns its
  refusals instead of rolling back, and its write uses a savepoint. So `spend/1` after
  `:user_not_assignable` still runs in a usable transaction. Its lock order (invoices by
  uuid, then the order) and its `metadata:` option (`nil` removes a key) are what the shop
  relies on.
- **The job.** Uniqueness covers the `scheduled` state only and replaces the args, so a
  proof made while the job runs queues another run. `{:more, _}` is answered only after
  progress, so it cannot snooze for ever.
- **The reset.** Only with a good link, a ticked box and an account the claim would refuse;
  one at a time per address; the link and the account are read again under the lock.
- **Privacy.** No address in job args, logs or activity rows; the "already in your account"
  answer needs the token of that very link.

## Runs, on the merged tree

| Configuration | Result |
|---|---|
| Hex core 3.13.0 and billing 0.31.0 | 6401 tests, 0 failures, 67 excluded |
| Core `main` (`50a5031`) and billing #78 (`6c6e309`) | 6473 tests, 0 failures, 4 excluded |

Each suite ran in three partitions, before the fix. With the fix, the claim page and
attach test files pass on the second configuration (77 tests). `credo --strict`, the
format check and dialyzer (Hex versions) are clean with it too.
`gettext.extract --check-up-to-date` is clean on the merged tree; the fix moves one line
reference in `default.pot`, so run `gettext.extract` and merge when applying it.
Not tried in a running host app or a browser.
