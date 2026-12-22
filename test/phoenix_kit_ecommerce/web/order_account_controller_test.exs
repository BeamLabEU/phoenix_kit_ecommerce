defmodule PhoenixKitEcommerce.Web.OrderAccountControllerTest do
  @moduledoc """
  The page behind the link of a guest who asked for an account
  (`GuestAccountClaim`): GET changes nothing, POST needs the CSRF token and
  uses the link once, and every refusal reads the same.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  defmodule BrokenSignInModule do
    @moduledoc "A module whose own ways into accounts cannot be read."
    def module_key, do: "broken_sign_in"
    def module_name, do: "Broken sign-in"
    def enabled?, do: false
    def sign_in_credentials(_user_uuid, _action), do: raise("the module's store is gone")
  end

  # The proof functions are missing from an older core, where the code that
  # calls them does not run but is still compiled.
  @compile {:no_warn_undefined, PhoenixKit.Users.Auth}

  import Ecto.Query
  import PhoenixKitEcommerce.ActivityLogAssertions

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

    # The link is spent.
    conn = post(build_conn(), GuestAccountClaim.path(order.uuid, token))
    assert redirected_to(conn) =~ "/users/log-in"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no longer valid"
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

    # With attaching off, only the link brings the order.
    Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")

    assert html_response(post(build_conn(), path), 200) =~
             "then open the link from the email again while it still works"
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
    end

    # A module that cannot say it holds no way in costs the account its mark,
    # so core resets and the claim is refused all the same.
    test "a reset that does not prove the account says so and offers no second one", ctx do
      ModuleRegistry.register(__MODULE__.BrokenSignInModule)
      on_exit(fn -> ModuleRegistry.unregister(__MODULE__.BrokenSignInModule) end)

      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})

      assert redirected_to(posted) =~ "/users/log-in"
      assert Phoenix.Flash.get(posted.assigns.flash, :error) =~ "Your account was reset"
      refute get_session(posted, :user_token)
      assert is_nil(PhoenixKitBilling.get_order(ctx.order.uuid).user_uuid)
      assert linked_providers(ctx.user) == 0
      refute Auth.get_user(ctx.user.uuid).hashed_password == ctx.user.hashed_password
      assert_activity_logged("shop.guest_account_reset", resource_uuid: ctx.user.uuid)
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

    test "changes nothing while the account has a key the reset would keep", ctx do
      Repo.insert!(%Key{
        user_uuid: ctx.user.uuid,
        name: "Integration",
        prefix: Base.encode16(:crypto.strong_rand_bytes(4), case: :lower),
        secret_hash: :crypto.strong_rand_bytes(32),
        personal: false
      })

      posted = post(ctx.conn, ctx.path, %{"reset_credentials" => "true", "confirm" => "true"})
      html = html_response(posted, 200)

      assert html =~ ~s(id="order-account-lasting-key")
      refute html =~ ~s(id="order-account-reset-all")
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
