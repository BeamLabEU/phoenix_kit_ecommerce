defmodule PhoenixKitEcommerce.Web.CheckoutUnsupportedPaymentTest do
  @moduledoc """
  An online payment option whose provider billing cannot open a hosted
  checkout for (`PhoenixKitBilling.Providers.hosted_checkout?/1`) is not
  offered, not accepted and not retried. A billing without that function
  behaves as before. The billing calls are `FakeProviders` and
  `FakeOnlinePayment`.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.DataCase
  alias PhoenixKitEcommerce.OnlinePayment
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Test.ConfiguredProviders
  alias PhoenixKitEcommerce.Test.FakeOnlinePayment
  alias PhoenixKitEcommerce.Test.FakeProviders

  @notice "#online-payment-unavailable"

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

  describe "OnlinePayment.checkout_supported?/1" do
    test "is false only for an online option whose provider has no hosted checkout" do
      refute OnlinePayment.checkout_supported?(%{type: "online", provider: "paypal"})
      assert OnlinePayment.checkout_supported?(%{type: "online", provider: "stripe"})
      assert OnlinePayment.checkout_supported?(%{type: "online", provider: nil})
      assert OnlinePayment.checkout_supported?(%{type: "offline", provider: "paypal"})
      assert OnlinePayment.checkout_supported?(nil)
    end

    test "is true for every option on a billing without hosted_checkout?/1" do
      FakeProviders.use_old()
      assert OnlinePayment.checkout_supported?(%{type: "online", provider: "paypal"})
      assert OnlinePayment.checkout_supported?(%{type: "online", provider: "everypay"}, "USD")
    end

    test "is false for a currency the provider does not take" do
      everypay = %{type: "online", provider: "everypay"}

      refute OnlinePayment.checkout_supported?(everypay, "EUR")
      assert OnlinePayment.checkout_supported?(everypay, "SEK")
      assert OnlinePayment.checkout_supported?(everypay)
      assert OnlinePayment.checkout_supported?(%{everypay | type: "offline"}, "USD")
    end

    if Code.ensure_loaded?(PhoenixKitBilling.Providers) and
         function_exported?(PhoenixKitBilling.Providers, :hosted_checkout?, 1) do
      test "asks the installed billing's providers" do
        FakeProviders.reset()
        ConfiguredProviders.configure!(:stripe)
        ConfiguredProviders.configure!(:paypal)

        refute OnlinePayment.checkout_supported?(%{type: "online", provider: "paypal"})
        assert OnlinePayment.checkout_supported?(%{type: "online", provider: "stripe"})
      end
    end

    if Code.ensure_loaded?(PhoenixKitBilling.Providers) and
         function_exported?(PhoenixKitBilling.Providers, :supports_currency?, 2) do
      test "asks the installed billing about the currency" do
        FakeProviders.reset()
        ConfiguredProviders.configure!(:stripe)
        ConfiguredProviders.configure!(:everypay)
        {:ok, _} = Settings.update_setting("billing_everypay_account_currency", "EUR")
        everypay = %{type: "online", provider: "everypay"}

        refute OnlinePayment.checkout_supported?(everypay, "USD")
        assert OnlinePayment.checkout_supported?(everypay, "EUR")
        assert OnlinePayment.checkout_supported?(%{type: "online", provider: "stripe"}, "USD")
      end
    end
  end

  describe "an option that does not take the cart's currency" do
    test "is refused on the cart and at conversion", %{cart: cart, user: user} do
      everypay = option!("everypay")

      assert {:error, :payment_option_unavailable} = Shop.set_cart_payment_option(cart, everypay)

      assert {:ok, %{payment_option_uuid: nil}} =
               Shop.auto_select_payment_option(cart, [everypay])

      profile = billing_profile!(user)
      assert {:error, :payment_not_possible} = convert(cart, profile)

      assert {:error, :payment_option_unavailable} =
               cart |> holding!(everypay) |> convert(profile)

      assert Billing.list_user_orders(user.uuid) == []
    end

    test "is not listed at checkout, and alone blocks the order", %{conn: conn, user: user} do
      everypay = option!("everypay")
      billing_profile!(user)

      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, ~s([phx-value-option_uuid="#{everypay.uuid}"]))
      assert has_element?(view, @notice)
      assert has_element?(view, "#checkout-confirm-order[disabled]")
    end

    test "gives an order placed with it no Pay now", %{conn: conn, user: user} do
      order = order!(user, option!("everypay"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      refute has_element?(view, "#pay-now-button")
      assert has_element?(view, @notice)
    end
  end

  describe "the context" do
    test "refuses to put the option on a cart, by struct or uuid", %{cart: cart} do
      paypal = option!("paypal")

      assert {:error, :payment_option_unavailable} = Shop.set_cart_payment_option(cart, paypal)

      assert {:error, :payment_option_unavailable} =
               Shop.set_cart_payment_option(cart, paypal.uuid)

      assert is_nil(Shop.get_cart(cart.uuid).payment_option_uuid)
    end

    test "does not auto-select it", %{cart: cart} do
      assert {:ok, updated} = Shop.auto_select_payment_option(cart, [option!("paypal")])
      assert is_nil(updated.payment_option_uuid)
    end

    test "refuses to convert a cart that already holds it", %{cart: cart, user: user} do
      cart = holding!(cart, option!("paypal"))

      billing_data = %{"email" => user.email, "first_name" => "Buyer", "country" => "EE"}

      assert {:error, :payment_option_unavailable} =
               Shop.convert_cart_to_order(cart, user_uuid: user.uuid, billing_data: billing_data)

      assert Billing.list_user_orders(user.uuid) == []
    end

    test "accepts it on a billing without hosted_checkout?/1", %{cart: cart} do
      FakeProviders.use_old()
      paypal = option!("paypal")

      assert {:ok, updated} = Shop.set_cart_payment_option(cart, paypal)
      assert updated.payment_option_uuid == paypal.uuid
    end

    test "does not start a payment for an order placed with it" do
      order = %{uuid: Ecto.UUID.generate(), order_number: "O-1", payment_option_uuid: nil}
      paypal = option!("paypal")

      assert {:error, :payment_not_possible} =
               OnlinePayment.start(%{order | payment_option_uuid: paypal.uuid}, %{})

      refute_received {:start_order_payment, _, _}
    end
  end

  describe "a cart when no active option can take its payment" do
    setup %{user: user} do
      %{profile: billing_profile!(user)}
    end

    test "is refused when it has something to pay", %{user: user, cart: cart, profile: profile} do
      option!("paypal")

      assert {:error, :payment_not_possible} = convert(cart, profile)
      assert Billing.list_user_orders(user.uuid) == []
      assert Shop.get_cart(cart.uuid).status == "active"
    end

    test "converts when it is free", ctx do
      option!("paypal")
      %{cart: cart} = buyer_of!(ctx.conn, digital_product(%{"price" => Decimal.new("0")}))

      assert Decimal.equal?(cart.total, 0)
      assert {:ok, _order} = convert(cart, profile_of!(cart))
    end

    test "converts when a price is still on request", ctx do
      option!("paypal")

      on_request = %{PriceDisplay.metadata_key() => PriceDisplay.build(%{}, false, true)}
      %{cart: cart} = buyer_of!(ctx.conn, digital_product(%{"metadata" => on_request}))
      {:ok, cart} = Shop.add_to_cart(cart, digital_product(), 1)

      assert Decimal.compare(cart.total, 0) == :gt
      assert {:ok, _order} = convert(cart, profile_of!(cart))
    end

    test "converts in a shop with no payment options", %{cart: cart, profile: profile} do
      assert {:ok, _order} = convert(cart, profile)
    end

    test "converts while one option can still be used", %{cart: cart, profile: profile} do
      option!("paypal")
      option!("cod", "offline")

      assert {:ok, _order} = convert(cart, profile)
    end

    test "converts on a billing without hosted_checkout?/1", %{cart: cart, profile: profile} do
      FakeProviders.use_old()
      option!("paypal")

      assert {:ok, _order} = convert(cart, profile)
    end
  end

  describe "the checkout page" do
    test "does not list the option and keeps the others", %{conn: conn} do
      paypal = option!("paypal")
      stripe = option!("stripe")
      cod = option!("cod", "offline")

      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, ~s([phx-value-option_uuid="#{paypal.uuid}"]))
      assert has_element?(view, ~s([phx-value-option_uuid="#{stripe.uuid}"]))
      assert has_element?(view, ~s([phx-value-option_uuid="#{cod.uuid}"]))
    end

    test "lists it on a billing without hosted_checkout?/1", %{conn: conn} do
      FakeProviders.use_old()
      paypal = option!("paypal")
      option!("cod", "offline")

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, ~s([phx-value-option_uuid="#{paypal.uuid}"]))
    end

    test "forgets the option a cart already holds", %{conn: conn, cart: cart} do
      paypal = option!("paypal")
      stripe = option!("stripe")
      cart = holding!(cart, paypal)

      {:ok, view, _html} = live(conn, "/checkout")

      assert Shop.get_cart(cart.uuid).payment_option_uuid == stripe.uuid

      view |> element("#checkout-confirm-order") |> render_click()
      assert_redirect(view, "https://pay.test/x")
    end

    test "pre-checks a remaining option after forgetting the held one", ctx do
      %{conn: conn, cart: cart} = ctx
      paypal = option!("paypal")

      assert_offered_option_recorded(conn, cart, paypal, fn -> :ok end)
    end

    test "does the same for a held option that was switched off", ctx do
      %{conn: conn, cart: cart} = ctx
      retired = option!("bank_transfer", "offline")

      assert_offered_option_recorded(conn, cart, retired, fn ->
        {:ok, _} = Billing.update_payment_option(retired, %{"active" => false})
      end)
    end

    test "refuses the order from a tab opened before the option stopped working", ctx do
      %{conn: conn, user: user} = ctx
      option!("paypal")
      billing_profile!(user)
      FakeProviders.use_old()
      {:ok, view, _html} = live(conn, "/checkout")
      FakeProviders.use_fake()

      view |> element("#checkout-confirm-order") |> render_click()
      {path, _flash} = assert_redirect(view)

      assert path =~ "/checkout"
      assert Billing.list_user_orders(user.uuid) == []
      refute_received {:start_order_payment, _, _}
    end

    test "refuses the order from a tab whose option another tab has dropped", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      stripe = option!("stripe")
      # Two options stay, so the second tab picks none of them itself.
      option!("cod", "offline")
      option!("bank_transfer", "offline")
      billing_profile!(user)
      {:ok, _} = Shop.set_cart_payment_option(cart, stripe)
      {:ok, first_tab, _html} = live(conn, "/checkout")

      {:ok, _} = Billing.update_payment_option(stripe, %{"active" => false})
      {:ok, _second_tab, _html} = live(conn, "/checkout")
      assert is_nil(Shop.get_cart(cart.uuid).payment_option_uuid)

      first_tab |> element("#checkout-confirm-order") |> render_click()
      {path, flash} = assert_redirect(first_tab)

      assert path =~ "/checkout"
      assert flash["error"] =~ "please pick another"
      assert Billing.list_user_orders(user.uuid) == []
    end

    test "asks to pick another only when there is another to pick", ctx do
      %{conn: conn, user: user} = ctx
      paypal = option!("paypal")
      billing_profile!(user)
      FakeProviders.use_old()
      {:ok, view, _html} = live(conn, "/checkout")
      {:ok, _} = Billing.update_payment_option(paypal, %{"active" => false})

      view |> element("#checkout-confirm-order") |> render_click()
      {_path, flash} = assert_redirect(view)

      assert flash["error"] == "The selected payment method is no longer available"
    end

    test "with no usable option left, says so once: the notice, not a flash too", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      stripe = option!("stripe")
      option!("paypal")
      billing_profile!(user)
      {:ok, _} = Shop.set_cart_payment_option(cart, stripe)
      {:ok, view, _html} = live(conn, "/checkout")
      {:ok, _} = Billing.update_payment_option(stripe, %{"active" => false})

      view |> element("#checkout-confirm-order") |> render_click()
      {path, flash} = assert_redirect(view)

      refute flash["error"]
      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, @notice, "Payment is not possible right now")
      assert Billing.list_user_orders(user.uuid) == []
    end

    test "with no option left places no order and says why", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      cart = holding!(cart, option!("paypal"))
      billing_profile!(user)

      {:ok, view, _html} = live(conn, "/checkout")

      assert is_nil(Shop.get_cart(cart.uuid).payment_option_uuid)
      assert has_element?(view, @notice, "Payment is not possible right now")
      assert has_element?(view, "#checkout-confirm-order[disabled]")

      # A disabled button guards nothing: the event is refused as well.
      render_click(view, "confirm_order", %{})

      assert Billing.list_user_orders(user.uuid) == []
      assert Shop.get_cart(cart.uuid).status == "active"
    end

    test "stays on review when the only option stops being usable unseen", ctx do
      %{conn: conn, user: user} = ctx
      billing_profile!(user)
      {:ok, view, _html} = live(conn, "/checkout")
      option!("paypal")

      view |> element("#checkout-confirm-order") |> render_click()

      assert has_element?(view, @notice)
      assert has_element?(view, "#checkout-confirm-order[disabled]")
      assert Billing.list_user_orders(user.uuid) == []
    end

    test "lets a free cart through with no option left", ctx do
      option!("paypal")

      %{conn: conn, user: user, cart: cart} =
        buyer_of!(ctx.conn, digital_product(%{"price" => Decimal.new("0")}))

      profile_of!(cart)

      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, @notice)
      refute has_element?(view, "#checkout-confirm-order[disabled]")
      view |> element("#checkout-confirm-order") |> render_click()
      assert [_order] = Billing.list_user_orders(user.uuid)
    end

    test "says nothing when there were no options to begin with", %{conn: conn, user: user} do
      billing_profile!(user)

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, "#checkout-confirm-order")
      refute has_element?(view, @notice)
    end
  end

  # Only the buyer met the refusal at checkout; the shop owner is told on the
  # dashboard.
  describe "the shop dashboard" do
    @dashboard "/en/admin/shop"

    test "names an active method checkout does not offer", %{conn: conn} do
      option!("stripe")
      option!("paypal")

      {:ok, view, _html} = live(conn, @dashboard)

      assert has_element?(view, "#shop-payment-options-unusable", "paypal")
      refute has_element?(view, "#shop-payment-options-unusable", "stripe")
      refute has_element?(view, "#shop-payment-blocked")
    end

    test "says buyers cannot pay when no active method can take the money", %{conn: conn} do
      option!("paypal")

      {:ok, view, _html} = live(conn, @dashboard)

      assert has_element?(view, "#shop-payment-blocked", "Buyers cannot pay for orders")
    end

    test "says nothing while every active method works", %{conn: conn} do
      option!("stripe")
      option!("cod", "offline")

      {:ok, view, _html} = live(conn, @dashboard)

      refute has_element?(view, "#shop-payment-blocked")
      refute has_element?(view, "#shop-payment-options-unusable")
    end
  end

  describe "the order page" do
    test "offers no Pay now and asks to contact the shop", %{conn: conn, user: user} do
      order = order!(user, option!("paypal"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}?payment=failed")

      assert has_element?(view, "#awaiting-payment")
      assert has_element?(view, @notice)
      refute has_element?(view, "#pay-now-button")
      refute has_element?(view, "#payment-start-failed")

      render_click(view, "pay_now", %{})
      refute_received {:start_order_payment, _, _}
    end

    test "ignores a pushed pay_now for an option that cannot be paid", ctx do
      %{conn: conn, user: user} = ctx
      order = order!(user, option!("paypal"))
      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      render_click(view, "pay_now", %{})

      refute has_element?(view, "#payment-start-failed")
      refute_received {:start_order_payment, _, _}
    end

    test "offers no Pay now once the order's online option is deleted", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      order = placed_and_deleted!(user, cart)

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      refute has_element?(view, "#pay-now-button")
      assert has_element?(view, @notice)
    end

    test "offers no Pay now once the order's option was made an offline one", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      stripe = option!("stripe")
      profile = billing_profile!(user)
      {:ok, cart} = Shop.set_cart_payment_option(cart, stripe)
      {:ok, order} = convert(cart, profile)
      {:ok, _} = Billing.update_payment_option(stripe, %{"type" => "offline"})

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      refute has_element?(view, "#pay-now-button")
      assert has_element?(view, @notice)
    end

    test "offers Pay now for an option that can be paid", %{conn: conn, user: user} do
      order = order!(user, option!("stripe"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#pay-now-button")
      refute has_element?(view, @notice)
    end

    test "offers Pay now on a billing without hosted_checkout?/1", %{conn: conn, user: user} do
      FakeProviders.use_old()
      order = order!(user, option!("paypal"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#pay-now-button")
    end
  end

  describe "the buyer's order details" do
    setup do
      Settings.update_boolean_setting_with_module("billing_enabled", true, "billing")
      :ok
    end

    test "link no Pay now and ask to contact the shop", %{conn: conn, user: user} do
      order = order!(user, option!("paypal"))

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

      refute has_element?(view, "#order-pay-now")
      assert has_element?(view, @notice)
    end

    test "link no Pay now once the order's online option is deleted", ctx do
      %{conn: conn, user: user, cart: cart} = ctx
      Settings.update_boolean_setting_with_module("billing_enabled", true, "billing")
      order = placed_and_deleted!(user, cart)

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

      refute has_element?(view, "#order-pay-now")
      assert has_element?(view, @notice)
    end

    test "link Pay now for an option that can be paid", %{conn: conn, user: user} do
      order = order!(user, option!("stripe"))

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

      assert has_element?(view, "#order-pay-now")
      refute has_element?(view, @notice)
    end
  end

  # ── fixtures ───────────────────────────────────────────────────────────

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

  # The buyer comes from /cart holding `held`: a live navigation mounts
  # connected only, so checkout is already subscribed to the cart when it
  # clears it, and hears that itself. Going on records an offered option.
  defp assert_offered_option_recorded(conn, cart, held, after_holding) do
    offered = [option!("stripe").uuid, option!("cod", "offline").uuid]
    {:ok, cart_view, _html} = live(conn, "/cart")
    holding!(cart, held)
    after_holding.()

    {:ok, view, _html} = live_redirect(cart_view, to: "/checkout")
    render(view)
    assert has_element?(view, ~s(input[name="payment_option"][checked]))

    view |> element(~s(button[phx-click="proceed_to_billing"])) |> render_click()
    assert Shop.get_cart(cart.uuid).payment_option_uuid in offered
  end

  # A cart that picked the option before billing stopped supporting it.
  defp holding!(cart, option) do
    FakeProviders.use_old()
    {:ok, cart} = Shop.set_cart_payment_option(cart, option)
    FakeProviders.use_fake()
    cart
  end

  defp billing_profile!(user) do
    {:ok, profile} =
      Billing.create_billing_profile(user, %{
        "type" => "individual",
        "first_name" => "Unsupported",
        "last_name" => "Payment",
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

  # An order placed with an online option that the shop then deleted: the
  # row is gone and the order's reference to it is nilled.
  defp placed_and_deleted!(user, cart) do
    stripe = option!("stripe")
    billing_profile = billing_profile!(user)
    {:ok, cart} = Shop.set_cart_payment_option(cart, stripe)

    {:ok, order} =
      Shop.convert_cart_to_order(cart, billing_profile_uuid: billing_profile.uuid)

    {:ok, _} = Billing.delete_payment_option(stripe)
    order = Billing.get_order(order.uuid)
    assert is_nil(order.payment_option_uuid)
    order
  end

  defp convert(cart, profile),
    do: Shop.convert_cart_to_order(cart, billing_profile_uuid: profile.uuid)

  # Another logged-in buyer, holding one `product`.
  defp buyer_of!(conn, product) do
    user = DataCase.fixture_user()
    {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
    %{conn: conn, user: user, cart: cart}
  end

  defp profile_of!(cart), do: billing_profile!(Auth.get_user!(cart.user_uuid))

  defp digital_product(overrides \\ %{}) do
    {:ok, product} =
      Shop.create_product(
        %{
          "title" => %{"en" => "Unsupported Pay #{System.unique_integer([:positive])}"},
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
