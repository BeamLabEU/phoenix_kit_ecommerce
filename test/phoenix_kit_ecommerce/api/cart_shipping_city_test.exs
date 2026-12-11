defmodule PhoenixKitEcommerce.API.CartShippingCityTest do
  @moduledoc """
  The city of the order through the cart API: choosing a method keeps it and
  drops a place stored while the cart had no method (before the city of the
  order, `set_cart_shipping/3` kept such a place for any method); neither the
  cart nor the shipping answer shows the city.
  """

  # async: false - the provider registry is application env.
  use PhoenixKitEcommerce.DataCase, async: false

  import PhoenixKitEcommerce.CartApiFixtures

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.API.CartHandlers
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.Shipping.{Destination, Locality, PickupPoint}
  alias PhoenixKitEcommerce.Test.Shipping.StubProvider

  setup do
    put_secret!()
    ensure_currencies!()

    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)
    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [StubProvider])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)
    end)

    StubProvider.put(%{})

    {:ok, carrier} =
      Shop.create_shipping_method(%{
        "name" => "Carrier",
        "price" => "7.00",
        "active" => true,
        "shipping_provider" => %{
          "provider" => "stub",
          "service" => "branch",
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Springfield"}},
          "pricing" => %{"markup_percent" => "0", "markup_fixed" => "0", "round_to" => "1"}
        }
      })

    token = new_token!()
    ctx = ctx_for(token)

    {:ok, _} =
      CartHandlers.set_cart_items(
        %{
          "cart_token" => token,
          "items" => [%{"product_id" => physical_product!().uuid, "quantity" => 1}]
        },
        ctx
      )

    %{carrier: carrier, token: token, ctx: ctx, cart: Repo.one!(Cart)}
  end

  test "choosing a method keeps the city, not a place stored without a method", t do
    {:ok, cart} = Shop.set_cart_shipping_city(t.cart, "Springfield")

    {:ok, _cart} =
      Shop.set_cart_shipping_destination(cart, %Destination{
        locality: %Locality{id: "L1", name: "Springfield"},
        pickup_point: %PickupPoint{id: "P1", name: "Branch 1"}
      })

    assert {:ok, answer} =
             CartHandlers.set_shipping(
               %{"cart_token" => t.token, "country" => "US", "method_id" => t.carrier.uuid},
               t.ctx
             )

    cart = Shop.get_cart!(t.cart.uuid)
    assert cart.shipping_method_uuid == t.carrier.uuid
    assert Shop.cart_shipping_destination(cart) == nil
    assert Shop.cart_shipping_city(cart) == "Springfield"
    refute inspect(answer) =~ "shipping_city"

    assert {:ok, view} = CartHandlers.get_cart(%{"cart_token" => t.token}, t.ctx)
    refute inspect(view) =~ "shipping_city"
  end
end
