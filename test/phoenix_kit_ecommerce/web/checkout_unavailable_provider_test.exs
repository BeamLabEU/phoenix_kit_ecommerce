defmodule PhoenixKitEcommerce.Web.CheckoutUnavailableProviderTest do
  @moduledoc """
  An online payment option whose provider is switched off or not configured in
  billing (`PhoenixKitBilling.Providers.provider_enabled?/1`) takes no new
  order, and the cart and checkout say so when nothing else can take the
  payment. The billing calls are `FakeProviders` and `FakeOnlinePayment`.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.DataCase
  alias PhoenixKitEcommerce.OnlinePayment
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Test.FakeOnlinePayment
  alias PhoenixKitEcommerce.Test.FakeProviders

  @notice "#online-payment-unavailable"

  defmodule RaisingProviders do
    @moduledoc false
    def all_providers, do: [:stripe]
    def provider_enabled?(_provider), do: raise("settings are not readable")
  end

  setup %{conn: conn} do
    on_exit(fn ->
      FakeProviders.reset()
      FakeOnlinePayment.reset()
    end)

    FakeProviders.use_fake()
    FakeOnlinePayment.put_result({:ok, %{invoice: %{}, url: "https://pay.test/x"}})

    for option <- Billing.list_payment_options() do
      {:ok, _} = Billing.update_payment_option(option, %{"active" => false})
    end

    user = DataCase.fixture_user()
    {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
    {:ok, cart} = Shop.add_to_cart(cart, digital_product(), 1)
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

    {:ok, conn: conn, user: user, cart: cart}
  end

  describe "OnlinePayment.checkout_supported?/2" do
    test "is false for a provider that is switched off" do
      FakeProviders.disable("stripe")

      refute OnlinePayment.checkout_supported?(online("stripe"))
      assert OnlinePayment.checkout_supported?(online("razorpay"))
      assert OnlinePayment.checkout_supported?(%{type: "offline", provider: "stripe"})
    end

    test "is false for a name billing does not know, without making an atom of it" do
      FakeProviders.reset()
      name = "no_such_provider_#{System.unique_integer([:positive])}"

      refute OnlinePayment.checkout_supported?(online(name), "USD")
      refute OnlinePayment.checkout_supported?(online(name))
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "is false when billing cannot answer" do
      Application.put_env(:phoenix_kit_ecommerce, :billing_providers_module, RaisingProviders)

      refute OnlinePayment.checkout_supported?(online("stripe"))
    end

    test "does not ask on a billing that cannot start a payment" do
      FakeOnlinePayment.put_old_billing()
      FakeProviders.disable("stripe")

      assert OnlinePayment.checkout_supported?(online("stripe"))
    end

    test "asks the installed billing whether the provider is configured" do
      FakeProviders.reset()
      refute OnlinePayment.checkout_supported?(online("stripe"))

      on_exit(fn ->
        Settings.update_setting("billing_stripe_enabled", "false")
        Settings.update_setting("billing_stripe_secret_key", "")
      end)

      Settings.update_setting("billing_stripe_enabled", "true")
      Settings.update_setting("billing_stripe_secret_key", "sk_test_available")

      assert OnlinePayment.checkout_supported?(online("stripe"))
    end
  end

  describe "a provider that is switched off" do
    test "is refused on the cart and not picked for it", %{cart: cart} do
      stripe = option!("stripe")
      FakeProviders.disable("stripe")

      assert {:error, :payment_option_unavailable} = Shop.set_cart_payment_option(cart, stripe)

      assert {:ok, %{payment_option_uuid: nil}} =
               Shop.auto_select_payment_option(cart, [stripe])
    end

    test "refuses the conversion of a cart that holds its option", %{cart: cart, user: user} do
      stripe = option!("stripe")
      option!("cod", "offline")
      profile = billing_profile!(user)
      {:ok, cart} = Shop.set_cart_payment_option(cart, stripe)
      FakeProviders.disable("stripe")

      assert {:error, :payment_option_unavailable} = convert(cart, profile)
      assert Billing.list_user_orders(user.uuid) == []
    end

    test "alone leaves nothing to pay with at conversion", %{cart: cart, user: user} do
      option!("stripe")
      FakeProviders.disable("stripe")

      assert {:error, :payment_not_possible} = convert(cart, billing_profile!(user))
    end

    test "is not listed at checkout", %{conn: conn} do
      stripe = option!("stripe")
      razorpay = option!("razorpay")
      cod = option!("cod", "offline")
      FakeProviders.disable("stripe")

      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, listed(stripe))
      assert has_element?(view, listed(razorpay))
      assert has_element?(view, listed(cod))
    end

    test "keeps Pay now on an order already placed", %{conn: conn, user: user} do
      order = order!(user, option!("stripe"))
      FakeProviders.disable("stripe")

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#pay-now-button")
      refute has_element?(view, @notice)
    end
  end

  describe "switched off while checkout is open" do
    setup %{cart: cart, user: user} do
      billing_profile!(user)
      stripe = option!("stripe")
      {:ok, cart} = Shop.set_cart_payment_option(cart, stripe)
      %{cart: cart, stripe: stripe}
    end

    test "places no order, says so and offers the others", ctx do
      %{conn: conn, user: user, stripe: stripe} = ctx
      razorpay = option!("razorpay")
      cod = option!("cod", "offline")

      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.disable("stripe")
      view |> element("#checkout-confirm-order") |> render_click()
      {path, flash} = assert_redirect(view)

      assert flash["error"] =~ "no longer available — please pick another"
      assert Billing.list_user_orders(user.uuid) == []
      refute_received {:start_order_payment, _, _}

      {:ok, view, _html} = live(conn, path)
      refute has_element?(view, listed(stripe))
      assert has_element?(view, listed(razorpay))
      assert has_element?(view, listed(cod))
      refute has_element?(view, @notice)
    end

    test "places no order and says so when nothing is left", ctx do
      %{conn: conn, user: user} = ctx

      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.disable("stripe")
      view |> element("#checkout-confirm-order") |> render_click()
      {path, flash} = assert_redirect(view)

      # The notice says it; no flash about the method beside it.
      refute flash["error"]
      assert Billing.list_user_orders(user.uuid) == []

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, @notice, "Payment is not possible right now")
    end
  end

  describe "switched off while the buyer is on the payment step" do
    setup do
      %{stripe: option!("stripe"), razorpay: option!("razorpay"), cod: option!("cod", "offline")}
    end

    test "choosing it takes it off the list and asks for another", ctx do
      %{conn: conn, stripe: stripe, razorpay: razorpay, cod: cod} = ctx
      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.disable("stripe")

      html = view |> element(listed(stripe)) |> render_click()

      assert html =~ "no longer available — please pick another"
      refute has_element?(view, listed(stripe))
      assert has_element?(view, listed(razorpay))
      assert has_element?(view, listed(cod))
      refute has_element?(view, @notice)
    end

    test "continuing with the last one says that nothing is left", ctx do
      %{conn: conn, cart: cart, cod: cod} = ctx
      {:ok, _} = Billing.update_payment_option(cod, %{"active" => false})
      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.disable("stripe")
      FakeProviders.disable("razorpay")

      html = view |> element(~s(button[phx-click="proceed_to_billing"])) |> render_click()

      # The notice says it; no flash about the method beside it.
      refute html =~ "The selected payment method is no longer available"
      refute html =~ "Please select a payment method"
      refute has_element?(view, ~s([phx-click="select_payment_option"]))
      assert has_element?(view, @notice, "Payment is not possible right now")
      assert Shop.get_cart(cart.uuid).payment_option_uuid == nil
    end
  end

  describe "a cart that cannot be paid" do
    # PayPal has no hosted checkout: an option the shop already left out, so
    # these two are about where the warning shows and nothing else.
    test "says so on the cart page", %{conn: conn} do
      option!("paypal")

      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, @notice, "Payment is not possible right now")
    end

    test "says so on the first checkout step", %{conn: conn} do
      option!("paypal")

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, ~s(button[phx-click="proceed_to_review"]))
      assert has_element?(view, @notice, "Payment is not possible right now")
    end

    test "says nothing while an option can take it", %{conn: conn} do
      option!("stripe")

      {:ok, view, _html} = live(conn, "/cart")
      refute has_element?(view, @notice)

      {:ok, view, _html} = live(conn, "/checkout")
      refute has_element?(view, @notice)
    end

    test "says nothing when there is nothing to pay now", %{conn: conn, cart: cart} do
      on_request = %{PriceDisplay.metadata_key() => PriceDisplay.build(%{}, false, true)}
      {:ok, _cart} = Shop.add_to_cart(cart, digital_product(%{"metadata" => on_request}), 1)
      option!("stripe")
      FakeProviders.disable("stripe")

      {:ok, view, _html} = live(conn, "/cart")
      refute has_element?(view, @notice)

      {:ok, view, _html} = live(conn, "/checkout")
      refute has_element?(view, @notice)
    end
  end

  describe "a method that appears while checkout is open" do
    setup do
      stripe = option!("stripe")
      FakeProviders.disable("stripe")
      %{stripe: stripe}
    end

    test "is offered for choosing before the review", %{conn: conn, stripe: stripe} = ctx do
      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @notice)

      FakeProviders.enable("stripe")
      view |> fill_billing_form(country: "US") |> render_change()
      view |> element(~s(button[phx-click="proceed_to_review"])) |> render_click()

      refute has_element?(view, "#checkout-confirm-order")
      assert has_element?(view, listed(stripe))

      view |> element(~s(button[phx-click="proceed_to_billing"])) |> render_click()
      view |> element("#checkout-confirm-order") |> render_click()

      assert [%{payment_option_uuid: uuid}] = Billing.list_user_orders(ctx.user.uuid)
      assert uuid == stripe.uuid
    end

    test "is offered when the cart changes on the review", ctx do
      %{conn: conn, user: user, cart: cart, stripe: stripe} = ctx
      billing_profile!(user)

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, "#checkout-confirm-order[disabled]")

      FakeProviders.enable("stripe")
      [item] = Shop.get_cart(cart.uuid).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      render(view)

      refute has_element?(view, "#checkout-confirm-order")
      assert has_element?(view, listed(stripe))
    end

    test "is not left out of an order confirmed on a stale review", ctx do
      %{conn: conn, user: user, stripe: stripe} = ctx
      billing_profile!(user)

      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.enable("stripe")
      html = render_click(view, "confirm_order")

      assert Billing.list_user_orders(user.uuid) == []
      assert html =~ "Please select a payment method"
      assert has_element?(view, listed(stripe))
      refute has_element?(view, @notice)

      view |> element(~s(button[phx-click="proceed_to_billing"])) |> render_click()
      view |> element("#checkout-confirm-order") |> render_click()

      assert [%{payment_option_uuid: uuid}] = Billing.list_user_orders(user.uuid)
      assert uuid == stripe.uuid
    end
  end

  describe "a refusal that leaves one method" do
    test "does not ask to pick another", %{conn: conn, user: user, cart: cart} do
      billing_profile!(user)
      {:ok, _cart} = Shop.set_cart_payment_option(cart, option!("stripe"))
      option!("cod", "offline")

      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.disable("stripe")
      view |> element("#checkout-confirm-order") |> render_click()
      {_path, flash} = assert_redirect(view)

      assert flash["error"] == "The selected payment method is no longer available"
    end
  end

  describe "convert_cart_to_order/2 with require_payment_option" do
    setup %{user: user} do
      %{profile: billing_profile!(user)}
    end

    test "refuses a cart that holds none of the usable methods", ctx do
      %{cart: cart, profile: profile, user: user} = ctx
      option!("stripe")

      assert {:error, :payment_option_required} = convert_requiring(cart, profile)
      assert Billing.list_user_orders(user.uuid) == []
      assert Shop.get_cart(cart.uuid).status == "active"
    end

    test "is off by default", %{cart: cart, profile: profile} do
      option!("stripe")

      assert {:ok, %{payment_option_uuid: nil}} = convert(cart, profile)
    end

    test "places an order in a shop with no methods", %{cart: cart, profile: profile} do
      assert {:ok, _order} = convert_requiring(cart, profile)
    end

    test "places an order with nothing to pay" do
      option!("stripe")
      user = DataCase.fixture_user()
      profile = billing_profile!(user)
      {:ok, free} = Shop.create_cart(user_uuid: user.uuid)
      {:ok, free} = Shop.add_to_cart(free, digital_product(%{"price" => Decimal.new("0")}), 1)

      assert {:ok, _order} = convert_requiring(free, profile)
    end
  end

  # ── fixtures ───────────────────────────────────────────────────────────

  defp online(provider), do: %{type: "online", provider: provider}

  defp listed(option), do: ~s([phx-value-option_uuid="#{option.uuid}"])

  defp option!(code, type \\ "online") do
    attrs = %{
      "name" => code,
      "code" => code,
      "type" => type,
      "active" => true,
      "requires_billing_profile" => false,
      "provider" => if(type == "online", do: code)
    }

    case Billing.get_payment_option_by_code(code) do
      nil ->
        {:ok, option} = Billing.create_payment_option(attrs)
        option

      option ->
        {:ok, option} = Billing.update_payment_option(option, attrs)
        option
    end
  end

  defp billing_profile!(user) do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Unavailable",
        "last_name" => "Provider",
        "email" => user.email,
        "address_line1" => "1 Test St",
        "city" => "Tallinn",
        "postal_code" => "10111",
        "country" => "EE",
        "is_default" => true
      })

    profile
  end

  defp order!(user, option) do
    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("10.00"),
        "currency" => "USD",
        "status" => "pending",
        "payment_option_uuid" => option.uuid,
        "billing_snapshot" => %{"email" => user.email},
        "line_items" => [
          %{"name" => "Thing", "quantity" => 1, "unit_price" => "10.00", "total" => "10.00"}
        ],
        "metadata" => %{"source" => "shop_checkout"}
      })

    order
  end

  defp convert(cart, profile),
    do: Shop.convert_cart_to_order(cart, billing_profile_uuid: profile.uuid)

  defp convert_requiring(cart, profile) do
    Shop.convert_cart_to_order(cart,
      billing_profile_uuid: profile.uuid,
      require_payment_option: true
    )
  end

  defp digital_product(overrides \\ %{}) do
    {:ok, product} =
      Shop.create_product(
        %{
          "title" => %{"en" => "Unavailable Pay #{System.unique_integer([:positive])}"},
          "price" => Decimal.new("10.00"),
          "status" => "active",
          "currency" => "USD",
          "product_type" => "digital",
          "requires_shipping" => false,
          "weight_grams" => 0
        }
        |> Map.merge(overrides)
      )

    product
  end
end
