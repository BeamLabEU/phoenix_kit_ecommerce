defmodule PhoenixKitEcommerce.Web.CheckoutPickupTest do
  @moduledoc """
  Checkout with a pickup shipping method (`metadata["pickup"]`): the address
  fields stay on the billing form but are not required, an order placed
  without them goes through, and its confirmation page shows no empty
  address parts. A cart that switches to a delivered method needs the
  address again.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitEcommerce, as: Shop

  @form "#checkout-billing-form"

  setup %{conn: conn} do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Pickup Checkout Widget"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    session_id = "checkout-pickup-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    conn =
      Plug.Test.init_test_session(conn, %{
        "shop_session_id" => session_id,
        "shop_session_trusted" => true
      })

    {:ok, conn: conn, cart: cart}
  end

  describe "a pickup method" do
    setup %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!(pickup: true), "EE")
      {:ok, cart: cart}
    end

    test "leaves the address fields on the form, not required", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/checkout")

      for field <- ~w(address_line1 city postal_code) do
        assert has_element?(view, "#checkout-billing-#{field}")
        refute has_element?(view, "#checkout-billing-#{field}[required]")
      end
    end

    test "places an order without an address", %{conn: conn, cart: cart} do
      {:ok, view, _html} = live(conn, "/checkout")

      html = continue(view)

      refute html =~ "Please fill in all required fields"
      assert has_element?(view, "button[phx-click='confirm_order']")

      view |> element("button[phx-click='confirm_order']") |> render_click()
      assert_redirect(view)

      assert Shop.get_cart!(cart.uuid).status == "converted"
    end

    test "the confirmation page shows no empty address parts", %{conn: conn, cart: cart} do
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: no_address())

      {:ok, _view, html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert html =~ "Pat"
      refute html =~ ", ,"
      refute html =~ ", EE"
    end

    test "a switch to a delivered method asks for the address again",
         %{conn: conn, cart: cart} do
      {:ok, view, _html} = live(conn, "/checkout")
      continue(view)
      assert has_element?(view, "button[phx-click='confirm_order']")

      {:ok, _cart} = Shop.set_cart_shipping(cart, method!(pickup: false), "EE")

      view |> element("button[phx-click='confirm_order']") |> render_click()

      assert has_element?(view, @form)
      assert has_element?(view, "#checkout-billing-address_line1.input-error")
      assert has_element?(view, "#checkout-billing-address_line1[required]")
      assert Shop.get_cart!(cart.uuid).status == "active"
    end
  end

  describe "a delivered method" do
    setup %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!(pickup: false), "EE")
      {:ok, cart: cart}
    end

    test "still requires the address", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, "#checkout-billing-address_line1[required]")
      assert continue(view) =~ "Please fill in all required fields"
      refute has_element?(view, "button[phx-click='confirm_order']")
    end
  end

  defp continue(view) do
    view |> form(@form, billing: no_address()) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
  end

  defp no_address do
    "EE"
    |> complete_billing("checkout-pickup")
    |> Map.merge(%{
      "first_name" => "Pat",
      "last_name" => "Collector",
      "address_line1" => "",
      "city" => "",
      "postal_code" => ""
    })
  end

  defp method!(pickup: pickup) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Method #{System.unique_integer([:positive])}",
        "price" => Decimal.new("5.00"),
        "active" => true,
        "pickup" => pickup
      })

    method
  end
end
