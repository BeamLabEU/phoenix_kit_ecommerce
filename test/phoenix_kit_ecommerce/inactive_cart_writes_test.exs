defmodule PhoenixKitEcommerce.InactiveCartWritesTest do
  @moduledoc """
  A stale tab must not rewrite the shipping or the payment option of a cart
  that has already been converted.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Cart

  setup do
    {:ok, cart} = Shop.create_cart(session_id: "inactive-#{System.unique_integer([:positive])}")

    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Standard #{System.unique_integer([:positive])}",
        "price" => Decimal.new("5.00"),
        "active" => true
      })

    Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [status: "converted"])

    {:ok, cart: cart, method: method}
  end

  test "shipping writes are refused", %{cart: cart, method: method} do
    assert {:error, :cart_not_active} = Shop.set_cart_shipping(cart, method, nil)
    assert {:error, :cart_not_active} = Shop.set_cart_shipping_country(cart, "EE")
    assert {:error, :cart_not_active} = Shop.clear_cart_shipping(cart)
    assert Shop.get_cart(cart.uuid).shipping_method_uuid == nil
  end

  test "payment option writes are refused", %{cart: cart} do
    option = Enum.at(Billing.list_payment_options(), 0)

    if option do
      assert {:error, :cart_not_active} = Shop.set_cart_payment_option(cart, option)
    end

    assert {:error, :cart_not_active} = Shop.set_cart_payment_option(cart, nil)
  end
end
