defmodule PhoenixKitEcommerce.Web.CheckoutGuestAccountTest do
  @moduledoc """
  What a guest sees of `shop_guest_account_mode`: the notice on the checkout
  steps, the "Create an account" box under `opt_in`, and the confirmation page,
  which promises only the email that was actually sent.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Test.Repo

  @form "#checkout-billing-form"

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
    end)

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Guest Account Widget"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, conn: conn, product: product}
  end

  describe "always" do
    test "promises the confirmation email and offers no box", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, html} = live(conn, "/checkout")

      assert html =~ "we&#39;ll send a confirmation email"
      refute has_element?(view, "#checkout-create-account")

      order = place(view, conn, unique_email())
      {:ok, _view, html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert html =~ "Confirm your account"
    end
  end

  describe "opt_in" do
    setup do
      Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
      :ok
    end

    test "offers an unticked box and promises no confirmation", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, html} = live(conn, "/checkout")

      assert has_element?(view, "#checkout-create-account")
      refute has_element?(view, "#checkout-create-account[checked]")
      refute html =~ "we&#39;ll send a confirmation email"
      assert has_element?(view, "#checkout-guest-notice")
    end

    test "without the box: no account, and the confirmation page asks nothing of the inbox",
         ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      email = unique_email()

      order = place(view, conn, email)

      assert is_nil(order.user_uuid)
      assert is_nil(Auth.get_user_by_email(email))

      {:ok, page, html} = live(conn, "/checkout/complete/#{order.uuid}")

      refute has_element?(page, "#guest-account-notice")
      refute html =~ "Confirm your account"
      refute html =~ "Check your inbox"
    end

    test "with the box: the page tells of a sign-in link, the same for a new and a known address",
         ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      new_email = unique_email()
      new_order = place(view, conn, new_email, create_account: true)
      assert new_order.user_uuid

      {:ok, owner} =
        Auth.register_user(%{"email" => unique_email(), "password" => "owner-password-123"})

      owner |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now(:second)) |> Repo.update!()

      {conn2, _cart} = guest_session(ctx)
      {:ok, view2, _html} = live(conn2, "/checkout")
      known_order = place(view2, conn2, owner.email, create_account: true)
      assert is_nil(known_order.user_uuid)

      new_notice = notice_text(conn, new_order, new_email)
      known_notice = notice_text(conn2, known_order, owner.email)

      assert new_notice =~ "sign-in link"
      refute new_notice =~ "Confirm your account"
      assert new_notice == known_notice
    end

    test "while sign-in links are off the box is not offered", ctx do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, "#checkout-create-account")
    end
  end

  defp guest_session(%{conn: conn, product: product}) do
    session_id = "guest-account-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    conn =
      Plug.Test.init_test_session(conn, %{
        "shop_session_id" => session_id,
        "shop_session_trusted" => true
      })

    {conn, cart}
  end

  defp place(view, _conn, email, opts \\ []) do
    billing =
      "EE"
      |> complete_billing("guest-account")
      |> Map.put("email", email)
      |> then(&if(opts[:create_account], do: Map.put(&1, "create_account", "true"), else: &1))

    view |> form(@form, billing: billing) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    view |> element("button[phx-click='confirm_order']") |> render_click()

    {path, _flash} = assert_redirect(view)
    [uuid] = Regex.run(~r{/checkout/complete/([0-9a-f-]+)}, path, capture: :all_but_first)
    PhoenixKitBilling.get_order(uuid)
  end

  defp notice_text(conn, order, email) do
    {:ok, page, _html} = live(conn, "/checkout/complete/#{order.uuid}")

    page
    |> element("#guest-account-notice")
    |> render()
    |> String.replace(email, "EMAIL")
  end

  defp unique_email, do: "guest-account-#{System.unique_integer([:positive])}@example.com"
end
