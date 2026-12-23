defmodule PhoenixKitEcommerce.Web.OrderAccountControllerTest do
  @moduledoc """
  The page behind the link of a guest who asked for an account
  (`GuestAccountClaim`): GET changes nothing, POST needs the CSRF token and
  uses the link once, and every refusal reads the same.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  defmodule StubSignInModule do
    @moduledoc """
    A module that signs people in, for the reset. It holds nothing; how it
    behaves is set per test. Core calls it in a task of its own, so the setting
    lives in `:persistent_term`.
    """
    def module_key, do: "stub_sign_in"
    def module_name, do: "Stub sign-in"
    def enabled?, do: false

    def behave(behaviour), do: :persistent_term.put(__MODULE__, behaviour)
    def forget, do: :persistent_term.erase(__MODULE__)

    def sign_in_credentials(_user_uuid, action),
      do: answer(:persistent_term.get(__MODULE__), action)

    defp answer(:broken, _action), do: raise("the module's store is gone")

    # Fine when asked ahead of the reset, gone by the time it is under way.
    defp answer(:breaks_on_end, :end), do: behave(:broken) && raise("the store is gone")
    defp answer(:breaks_on_end, :count), do: 0
  end

  # The proof functions are missing from an older core, where the code that
  # calls them does not run but is still compiled.
  @compile {:no_warn_undefined, PhoenixKit.Users.Auth}

  import Ecto.Query
  import ExUnit.CaptureLog
  import PhoenixKitEcommerce.ActivityLogAssertions

  import PhoenixKitEcommerce.OrderFixtures, only: [invoiced_after_lock: 3, locks_taken: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.API.Keys.Key
  alias PhoenixKit.ModuleRegistry
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.OAuthProvider
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.Test.Repo

  setup do
    Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
    Settings.update_boolean_setting("magic_link_login_enabled", true)

    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
    end)

    :ok
  end

  test "GET shows the card and changes nothing", %{conn: conn} do
    {order, token} = place_order()

    conn = get(conn, GuestAccountClaim.path(order.uuid, token))

    html = html_response(conn, 200)
    assert html =~ ~s(id="order-account-continue")
    assert html =~ order.order_number
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    assert users_with_email(order.billing_snapshot["email"]) == 0
    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
  end

  test "POST makes the account, attaches the order and signs the buyer in on their orders",
       %{conn: conn} do
    {order, token} = place_order()
    email = order.billing_snapshot["email"]

    conn = post(conn, GuestAccountClaim.path(order.uuid, token))

    assert redirected_to(conn) =~ "/dashboard/orders"
    assert get_session(conn, :user_token)

    user = Auth.get_user_by_email(email)
    refute is_nil(user.confirmed_at)
    assert PhoenixKitBilling.get_order(order.uuid).user_uuid == user.uuid

    # The link is spent. A second submit, sent before the first answered, has no
    # session yet: it is told where the order is and signs nobody in.
    conn = post(build_conn(), GuestAccountClaim.path(order.uuid, token))
    assert redirected_to(conn) =~ "/users/log-in"

    assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
             "This order is already in your account."

    refute get_session(conn, :user_token)
  end

  test "the order goes to the account of its own email, not to whoever is signed in here",
       %{conn: conn} do
    {order, token} = place_order()

    {:ok, other} =
      Auth.register_user(%{
        "email" => "other-#{System.unique_integer([:positive])}@example.com",
        "password" => "other-user-pass-123"
      })

    other_session = Auth.generate_user_session_token(other)

    conn =
      conn
      |> Plug.Test.init_test_session(%{user_token: other_session})
      |> post(GuestAccountClaim.path(order.uuid, token))

    assert redirected_to(conn) =~ "/dashboard/orders"

    buyer = Auth.get_user_by_email(order.billing_snapshot["email"])
    assert PhoenixKitBilling.get_order(order.uuid).user_uuid == buyer.uuid
    refute buyer.uuid == other.uuid

    signed_in = get_session(conn, :user_token)
    refute signed_in == other_session
    assert Auth.get_user_by_session_token(signed_in).uuid == buyer.uuid
  end

  test "POST without the CSRF token changes nothing", %{conn: conn} do
    {order, token} = place_order()

    refused = Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)

    assert_error_sent 403, fn -> post(refused, GuestAccountClaim.path(order.uuid, token)) end

    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    assert users_with_email(order.billing_snapshot["email"]) == 0
    assert {:ok, _order} = GuestAccountClaim.peek(order.uuid, token)
  end

  test "an unconfirmed account somebody registered: same answer as a dead link, nothing signed in",
       %{conn: conn} do
    {order, token} = place_order()
    squatter = unconfirmed_registered_user(order.billing_snapshot["email"])

    conn = post(conn, GuestAccountClaim.path(order.uuid, token))

    assert redirected_to(conn) =~ "/users/log-in"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer valid"
    refute get_session(conn, :user_token)
    assert is_nil(Auth.get_user(squatter.uuid).confirmed_at)
    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
  end

  test "a wrong token, on GET or POST, gives the same refusal", %{conn: conn} do
    {order, _token} = place_order()

    for conn <- [
          get(conn, GuestAccountClaim.path(order.uuid, "nope")),
          post(build_conn(), GuestAccountClaim.path(order.uuid, "nope")),
          get(build_conn(), GuestAccountClaim.path(Ecto.UUID.generate(), "nope"))
        ] do
      assert redirected_to(conn) =~ "/users/log-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer valid"
    end

    assert users_with_email(order.billing_snapshot["email"]) == 0
  end

  @tag :needs_email_proof
  test "a link whose order a proof has already attached says so, on GET and POST",
       %{conn: conn} do
    {order, token} = place_order()
    set_placed_an_hour_ago(order)
    owner = proven_user(order.billing_snapshot["email"])
    assert :ok = GuestAccountClaim.attach_earlier_order(order.uuid, owner.uuid)
    path = GuestAccountClaim.path(order.uuid, token)

    for conn <- [get(conn, path), post(build_conn(), path)] do
      assert redirected_to(conn) =~ "/users/log-in"

      assert Phoenix.Flash.get(conn.assigns.flash, :info) ==
               "This order is already in your account."

      assert is_nil(Phoenix.Flash.get(conn.assigns.flash, :error))
      assert get_session(conn, :user_return_to) =~ "/dashboard/orders"
      refute get_session(conn, :user_token)
    end

    # Its owner, signed in here, goes straight to their orders.
    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{user_token: Auth.generate_user_session_token(owner)})
      |> get(path)

    assert redirected_to(conn) =~ "/dashboard/orders"
  end

  @tag :needs_email_proof
  test "an account somebody else may enter: a card asks to reset its password",
       %{conn: conn} do
    {order, token} = place_order()
    user = confirmed_user(order.billing_snapshot["email"])
    path = GuestAccountClaim.path(order.uuid, token)

    posted = post(conn, path)
    html = html_response(posted, 200)

    assert html =~ ~s(id="order-account-reset")
    assert html =~ ~s(id="order-account-reset-password")
    assert html =~ "/users/reset-password"
    assert html =~ "the order is added by itself"
    assert html =~ "passkey, a linked social sign-in or an API key"
    assert html =~ ~s(id="order-account-not-now")
    refute html =~ "Sign out first"
    refute get_session(posted, :user_token)
    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    # The link is still good.
    assert html_response(get(build_conn(), path), 200)

    # A signed-in visitor cannot use the reset page: no button, told to sign out.
    signed_in =
      build_conn()
      |> Plug.Test.init_test_session(%{user_token: Auth.generate_user_session_token(user)})
      |> post(path)
      |> html_response(200)

    assert signed_in =~ "Sign out first"
    refute signed_in =~ ~s(id="order-account-reset-password")

    # A session that has ended signs nobody in: the reset page takes them.
    ended_token = Auth.generate_user_session_token(user)
    Auth.delete_user_session_token(ended_token)

    ended =
      build_conn()
      |> Plug.Test.init_test_session(%{user_token: ended_token})
      |> post(path)
      |> html_response(200)

    refute ended =~ "Sign out first"
    assert ended =~ ~s(id="order-account-reset-password")

    # With attaching off, only the link brings the order.
    Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")

    assert html_response(post(build_conn(), path), 200) =~
             "then open the link from the email again while it still works"
  end

  # Billing's `assign_order_user/3` does the write where billing has it; the
  # stand-ins drive the answers a sandboxed test cannot provoke.
  describe "writing the order" do
    test "billing busy: the card asks to try again, and nothing is written", %{conn: conn} do
      calls = stand_in_billing(fn _call -> {:error, :invoices_busy} end)
      {order, token} = place_order()

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert html_response(posted, 200) =~ ~s(id="order-account-busy")
      refute get_session(posted, :user_token)
      assert :counters.get(calls, 1) == 3
      assert_nothing_written(order, token)
    end

    test "billing busy once: the second go gets through", %{conn: conn} do
      calls =
        stand_in_billing(fn
          1 -> {:error, :invoices_busy}
          _ -> {:ok, :order}
        end)

      {order, token} = place_order()

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert :counters.get(calls, 1) == 2
    end

    test "billing refuses the order: the link is not spent", %{conn: conn} do
      stand_in_billing(fn _call -> {:error, :already_assigned} end)
      {order, token} = place_order()

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/users/log-in"
      refute get_session(posted, :user_token)
      assert_nothing_written(order, token)
    end

    # A nested rollback leaves the claim's own transaction unable to go on.
    test "billing rolls its own write back: nothing is written, the link stays", %{conn: conn} do
      billing_assign(fn _order, _user, _opts ->
        Repo.transaction(fn ->
          Repo.rollback(
            Ecto.Changeset.add_error(Ecto.Changeset.change({%{}, %{}}), :user_uuid, "x")
          )
        end)
      end)

      {order, token} = place_order()

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/users/log-in"
      refute get_session(posted, :user_token)
      assert_nothing_written(order, token)
    end

    test "billing will not give orders to that account: the link is spent", %{conn: conn} do
      stand_in_billing(fn _call -> {:error, :user_not_assignable} end)
      {order, token} = place_order()

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/users/log-in"
      assert Phoenix.Flash.get(posted.assigns.flash, :error) =~ "no longer valid"
      refute get_session(posted, :user_token)
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
      assert {:error, :invalid} = GuestAccountClaim.peek(order.uuid, token)
    end

    # Billing deadlocks with a payment if its caller holds the order first.
    test "the claim locks the order's invoices before the order", %{conn: conn} do
      {order, token} = place_order()

      locks = locks_taken(fn -> post(conn, GuestAccountClaim.path(order.uuid, token)) end)

      assert PhoenixKitBilling.get_order(order.uuid).user_uuid
      assert [:invoices, :order | _] = locks
    end

    # One made in between would be locked under the order, against a payment
    # that holds it and waits for the order.
    test "an invoice made while the order was locked: the claim starts over", %{conn: conn} do
      billing_assign(false)
      {order, token} = place_order()

      {posted, locked} =
        invoiced_after_lock(order, 1, fn ->
          post(conn, GuestAccountClaim.path(order.uuid, token))
        end)

      assert locked == 2
      assert redirected_to(posted) =~ "/dashboard/orders"
      assert PhoenixKitBilling.get_order(order.uuid).user_uuid
    end

    test "an invoice made every time: the card asks to try again", %{conn: conn} do
      billing_assign(false)
      {order, token} = place_order()

      {posted, locked} =
        invoiced_after_lock(order, 3, fn ->
          post(conn, GuestAccountClaim.path(order.uuid, token))
        end)

      assert locked == 3
      assert html_response(posted, 200) =~ ~s(id="order-account-busy")
      assert_nothing_written(order, token)
    end

    test "a billing without the function: the shop writes the order itself", %{conn: conn} do
      billing_assign(false)
      {order, token} = place_order()
      revision = PhoenixKitBilling.Order.revision(PhoenixKitBilling.get_order(order.uuid))

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert_given(order, revision)
      refute_activity_logged("billing.order_user_assigned")
    end

    @tag :needs_billing_assign
    test "billing gives the order its user, once, and logs who asked", %{conn: conn} do
      {order, token} = place_order()
      revision = PhoenixKitBilling.Order.revision(PhoenixKitBilling.get_order(order.uuid))

      posted = post(conn, GuestAccountClaim.path(order.uuid, token))

      assert redirected_to(posted) =~ "/dashboard/orders"
      user = assert_given(order, revision)

      assert_activity_logged("billing.order_user_assigned",
        resource_uuid: order.uuid,
        actor_uuid: user
      )

      assert_activity_logged("shop.guest_account_claimed", resource_uuid: order.uuid)
    end
  end

  describe "reset everything and add this order" do
    @describetag :needs_email_proof

    setup do
      {order, token} = place_order()
      user = confirmed_user(order.billing_snapshot["email"])

      Repo.insert!(%OAuthProvider{
        user_uuid: user.uuid,
        provider: "google",
        provider_uid: "stranger-#{System.unique_integer([:positive])}"
      })

      %{order: order, token: token, user: user, path: GuestAccountClaim.path(order.uuid, token)}
    end

    test "ends every other way in, attaches the order and signs the buyer in", ctx do
      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert get_session(posted, :user_token)
      assert PhoenixKitBilling.get_order(ctx.order.uuid).user_uuid == ctx.user.uuid
      assert linked_providers(ctx.user) == 0
      refute Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
      assert %{exclusive: true} = Auth.email_proof(Auth.get_user(ctx.user.uuid))
      assert_activity_logged("shop.guest_account_reset", resource_uuid: ctx.user.uuid)
      assert reset_lock_free?(ctx)
    end

    # What core can see it asks first; this appears once the reset is under way.
    test "a reset that does not prove the account says so and offers no second one", ctx do
      stub_module(:breaks_on_end)

      posted = confirm_reset(ctx)

      assert redirected_to(posted) =~ "/users/log-in"
      assert Phoenix.Flash.get(posted.assigns.flash, :error) =~ "Your account was reset"
      refute get_session(posted, :user_token)
      assert is_nil(PhoenixKitBilling.get_order(ctx.order.uuid).user_uuid)
      assert linked_providers(ctx.user) == 0
      refute Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
      assert_activity_logged("shop.guest_account_reset", resource_uuid: ctx.user.uuid)
    end

    test "a second submit that finds the order added says it is in the account", ctx do
      posted =
        during_reset(fn -> other_request_adds(ctx.order, ctx.user) end, fn ->
          confirm_reset(ctx)
        end)

      assert redirected_to(posted) =~ "/users/log-in"

      assert Phoenix.Flash.get(posted.assigns.flash, :info) =~ "set a new one by email"
      assert is_nil(Phoenix.Flash.get(posted.assigns.flash, :error))
    end

    test "submitted again after it worked: says where the order is and how to get in", ctx do
      assert redirected_to(confirm_reset(ctx)) =~ "/dashboard/orders"
      password = Auth.get_user(ctx.user.uuid).hashed_password

      again = confirm_reset(%{ctx | conn: build_conn()})

      assert redirected_to(again) =~ "/users/log-in"

      assert Phoenix.Flash.get(again.assigns.flash, :info) ==
               "This order is already in your account. If the reset removed your password, set a new one by email."

      refute get_session(again, :user_token)
      assert Auth.get_user(ctx.user.uuid).hashed_password == password
    end

    test "another request holds the address: the card asks to press again", ctx do
      Application.put_env(:phoenix_kit_ecommerce, :reset_lock_wait_ms, 200)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :reset_lock_wait_ms) end)

      posted = while_another_resets(ctx, :keeps_on, fn -> confirm_reset(ctx) end)

      assert html_response(posted, 200) =~ ~s(id="order-account-busy")
      refute_activity_logged("shop.guest_account_reset")
      assert_untouched(ctx)
      assert {:ok, _order} = GuestAccountClaim.peek(ctx.order.uuid, ctx.token)
    end

    # A second reset would end the session the first request just made.
    test "waits for the reset under way, then resets nothing again", ctx do
      meanwhile = fn ->
        {:ok, user} =
          Auth.confirm_user_from_external_proof(Auth.get_user(ctx.user.uuid),
            reset_credentials: true,
            method: "external_proof"
          )

        send(self(), {:session, Auth.generate_user_session_token(user)})
      end

      posted = while_another_resets(ctx, meanwhile, fn -> confirm_reset(ctx) end)

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert_received {:session, session}
      assert Auth.get_user_by_session_token(session)
      refute_activity_logged("shop.guest_account_reset")
    end

    test "the link is used up while it waits: nothing is reset", ctx do
      meanwhile = fn -> other_request_adds(ctx.order, ctx.user) end

      posted = while_another_resets(ctx, meanwhile, fn -> confirm_reset(ctx) end)

      assert redirected_to(posted) =~ "/users/log-in"
      assert Phoenix.Flash.get(posted.assigns.flash, :info) =~ "already in your account"
      refute_activity_logged("shop.guest_account_reset")
      assert linked_providers(ctx.user) == 1
      assert Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
    end

    # What a transaction-mode pooler does: the unlock reaches a connection that
    # does not hold the lock.
    test "a lock no longer held when it is released is logged, without the address", ctx do
      release = fn ->
        Repo.query!("SELECT pg_advisory_unlock(hashtext($1))", [reset_lock_key(ctx)])
      end

      log =
        capture_log([level: :warning], fn ->
          during_reset(release, fn -> confirm_reset(ctx) end)
        end)

      assert log =~ "reset lock was not released"
      refute log =~ ctx.order.billing_snapshot["email"]
    end

    # The account is reset and proven, only the order could not be written.
    test "billing busy after the reset: the card asks to press again", ctx do
      stand_in_billing(fn _call -> {:error, :invoices_busy} end)

      posted = confirm_reset(ctx)

      assert html_response(posted, 200) =~ ~s(id="order-account-busy")
      assert is_nil(PhoenixKitBilling.get_order(ctx.order.uuid).user_uuid)
      assert linked_providers(ctx.user) == 0
      assert {:ok, _order} = GuestAccountClaim.peek(ctx.order.uuid, ctx.token)
    end

    test "offers no reset, and runs none, while a module cannot be checked", ctx do
      stub_module(:broken)

      card = ctx.conn |> post(ctx.path) |> html_response(200)
      assert card =~ ~s(id="order-account-reset-blocked")
      assert card =~ "cannot be checked right now"
      refute card =~ ~s(id="order-account-reset-all")

      posted = confirm_reset(ctx)

      assert html_response(posted, 200) =~ ~s(id="order-account-reset-blocked")
      assert_untouched(ctx)
    end

    test "offers no reset on a core that cannot say what would be left", ctx do
      Application.put_env(:phoenix_kit_ecommerce, :core_credential_reset, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :core_credential_reset) end)

      card = ctx.conn |> post(ctx.path) |> html_response(200)
      assert card =~ ~s(id="order-account-reset")
      refute card =~ ~s(id="order-account-reset-all")
      refute card =~ ~s(id="order-account-reset-blocked")

      assert ctx |> confirm_reset() |> html_response(200) =~ ~s(id="order-account-reset")
      assert_untouched(ctx)
    end

    test "resets nothing on an account that is proven already", ctx do
      Repo.delete_all(from(p in OAuthProvider, where: p.user_uuid == ^ctx.user.uuid))

      {:ok, _} =
        Auth.reset_user_password(ctx.user, %{password: "proving-password-12345"},
          proves_address: true
        )

      Repo.insert!(%OAuthProvider{
        user_uuid: ctx.user.uuid,
        provider: "google",
        provider_uid: "own"
      })

      proven = Auth.get_user(ctx.user.uuid)

      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert linked_providers(proven) == 1
      assert Auth.get_user(proven.uuid).hashed_password == proven.hashed_password
      refute_activity_logged("shop.guest_account_reset")
    end

    test "resets nothing on a core without proofs", ctx do
      Application.put_env(:phoenix_kit_ecommerce, :core_email_proof, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :core_email_proof) end)

      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})

      assert redirected_to(posted) =~ "/dashboard/orders"
      assert linked_providers(ctx.user) == 1
      assert Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
      refute_activity_logged("shop.guest_account_reset")
    end

    test "changes nothing without the ticked box", ctx do
      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true"})

      assert html_response(posted, 200) =~ ~s(id="order-account-reset-all")
      assert_untouched(ctx)
    end

    test "changes nothing on a link that is not good", ctx do
      path = GuestAccountClaim.path(ctx.order.uuid, "another-token")
      posted = post(ctx.conn, path, %{"reset_credentials" => "true", "confirm" => "true"})

      assert redirected_to(posted) =~ "/users/log-in"
      assert_untouched(ctx)
    end

    test "offers no reset, and runs none, while the account has a key it would keep", ctx do
      Repo.insert!(%Key{
        user_uuid: ctx.user.uuid,
        name: "Integration",
        prefix: Base.encode16(:crypto.strong_rand_bytes(4), case: :lower),
        secret_hash: :crypto.strong_rand_bytes(32),
        personal: false
      })

      card = ctx.conn |> post(ctx.path) |> html_response(200)
      assert card =~ ~s(id="order-account-reset-blocked")
      assert card =~ "an API key that a full reset does not end"
      refute card =~ ~s(id="order-account-reset-all")

      assert ctx |> confirm_reset() |> html_response(200) =~ ~s(id="order-account-reset-blocked")
      assert_untouched(ctx)
    end
  end

  @tag :needs_email_proof
  test "asking for a reset for an address with no account just uses the link", %{conn: conn} do
    {order, token} = place_order()
    path = GuestAccountClaim.path(order.uuid, token)

    posted = post(conn, path, %{"reset_credentials" => "true", "confirm" => "true"})

    assert redirected_to(posted) =~ "/dashboard/orders"
    assert PhoenixKitBilling.get_order(order.uuid).user_uuid
    refute_activity_logged("shop.guest_account_reset")
  end

  defp billing_assign(value) do
    Application.put_env(:phoenix_kit_ecommerce, :billing_assign_user, value)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :billing_assign_user) end)
  end

  # `answer` takes the number of the call. Returns the counter of the calls.
  defp stand_in_billing(answer) do
    calls = :counters.new(1, [])

    billing_assign(fn _order, _user, _opts ->
      :counters.add(calls, 1, 1)
      answer.(:counters.get(calls, 1))
    end)

    calls
  end

  # Neither the order nor an account for its address, and the link still good.
  defp assert_nothing_written(order, token) do
    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    assert users_with_email(order.billing_snapshot["email"]) == 0
    assert {:ok, _order} = GuestAccountClaim.peek(order.uuid, token)
  end

  # The order's owner, one revision on, with the claim's marks.
  defp assert_given(order, revision) do
    stored = PhoenixKitBilling.get_order(order.uuid)

    assert stored.user_uuid == Auth.get_user_by_email(order.billing_snapshot["email"]).uuid
    assert PhoenixKitBilling.Order.revision(stored) == revision + 1
    assert stored.metadata["guest_account_claimed_at"]
    assert %{"hash" => _, "email_hash" => _} = stored.metadata["guest_account_claim_used"]
    refute Map.has_key?(stored.metadata, "guest_account_claim")

    stored.user_uuid
  end

  # Another request for the same address holds the reset's lock, on a
  # connection of its own. `meanwhile` is what it gets done while this one
  # waits, after which it lets go; `:keeps_on` holds on until `fun` returns.
  defp while_another_resets(ctx, meanwhile, fun) do
    test = self()
    key = reset_lock_key(ctx)

    holder =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.query!("SELECT pg_advisory_lock(hashtext($1))", [key])
          send(test, :held)
          receive do: (:let_go -> :ok)
          Repo.query!("SELECT pg_advisory_unlock(hashtext($1))", [key])
          send(test, :let_go_done)
        end)
      end)

    assert_receive :held
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and is_function(meanwhile) and refused_lock?(meta) do
          :telemetry.detach(id)
          meanwhile.()
          send(holder.pid, :let_go)
          receive do: (:let_go_done -> :ok)
        end
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
      send(holder.pid, :let_go)
      Task.await(holder)
    end
  end

  defp refused_lock?(%{query: query, result: {:ok, %{rows: [[false]]}}}),
    do: query =~ "pg_try_advisory_lock"

  defp refused_lock?(_meta), do: false

  defp reset_lock_key(ctx), do: "guest_account_reset:" <> ctx.order.billing_snapshot["email"]

  # Whether a connection other than the test's could take the reset's lock now.
  defp reset_lock_free?(ctx) do
    key = reset_lock_key(ctx)

    Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> takes_lock?(key) end) end)
    |> Task.await()
  end

  defp takes_lock?(key) do
    %{rows: [[free?]]} = Repo.query!("SELECT pg_try_advisory_lock(hashtext($1))", [key])
    if free?, do: Repo.query!("SELECT pg_advisory_unlock(hashtext($1))", [key])
    free?
  end

  defp confirm_reset(ctx),
    do: post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})

  defp stub_module(behaviour) do
    __MODULE__.StubSignInModule.behave(behaviour)
    ModuleRegistry.register(__MODULE__.StubSignInModule)

    on_exit(fn ->
      ModuleRegistry.unregister(__MODULE__.StubSignInModule)
      __MODULE__.StubSignInModule.forget()
    end)
  end

  # Runs `meanwhile` once, as the reset in `fun` removes the linked provider,
  # in the test's own process: the reset's lock holds the sandbox's connection,
  # so no other process can reach the database then.
  defp during_reset(meanwhile, fun) do
    id = {__MODULE__, make_ref()}
    test = self()

    :telemetry.attach(
      id,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and provider_removal?(meta) do
          :telemetry.detach(id)
          meanwhile.()
          send(self(), :ran_during_reset)
        end
      end,
      nil
    )

    try do
      result = fun.()
      assert_received :ran_during_reset
      result
    after
      :telemetry.detach(id)
    end
  end

  defp provider_removal?(%{source: "phoenix_kit_user_oauth_providers", query: "DELETE" <> _}),
    do: true

  defp provider_removal?(_meta), do: false

  # What a request that got there first leaves on the order.
  defp other_request_adds(order, user) do
    order = PhoenixKitBilling.get_order(order.uuid)
    {claim, metadata} = Map.pop(order.metadata, "guest_account_claim")
    used = Map.take(claim, ["hash", "email_hash"])

    order
    |> Ecto.Changeset.change(
      user_uuid: user.uuid,
      metadata: Map.put(metadata, "guest_account_claim_used", used)
    )
    |> Repo.update!()
  end

  defp assert_untouched(ctx) do
    assert is_nil(PhoenixKitBilling.get_order(ctx.order.uuid).user_uuid)
    assert linked_providers(ctx.user) == 1
    assert Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
  end

  defp linked_providers(user) do
    Repo.aggregate(from(p in OAuthProvider, where: p.user_uuid == ^user.uuid), :count)
  end

  # A proof and an order are compared to the second.
  defp set_placed_an_hour_ago(order) do
    order
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(:second), -3600))
    |> Repo.update!()
  end

  defp proven_user(email) do
    {:ok, stub} = Auth.create_guest_user(%{email: email})

    {:ok, user} =
      Auth.confirm_user_from_external_proof(stub, method: "magic_link")

    user
  end

  defp confirmed_user(email) do
    {:ok, user} = Auth.register_user(%{"email" => email, "password" => "owner-password-123"})

    user
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()
  end

  # The mailed link of a fresh opt_in order that asked for an account.
  defp place_order do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Account Link Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.create_cart(session_id: "acct-link-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    email = "acct-link-#{System.unique_integer([:positive])}@example.com"
    data = "EE" |> complete_billing("acct-link") |> Map.put("email", email)

    {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data, create_account: true)

    assert_received {:email, mail}
    [_, token] = Regex.run(~r|/checkout/account/#{order.uuid}/([A-Za-z0-9_\-]+)|, mail.text_body)
    {order, token}
  end

  defp users_with_email(email),
    do: Repo.aggregate(from(u in PhoenixKit.Users.Auth.User, where: u.email == ^email), :count)

  defp unconfirmed_registered_user(email) do
    {:ok, _first} =
      Auth.register_user(%{
        "email" => "first-#{System.unique_integer([:positive])}@example.com",
        "password" => "first-user-pass-123"
      })

    {:ok, user} =
      Auth.register_user(%{"email" => email, "password" => "squatter-password-123"})

    user |> Ecto.Changeset.change(confirmed_at: nil) |> Repo.update!()
  end
end
