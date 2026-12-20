defmodule PhoenixKitEcommerce.ShippingPickupTest do
  @moduledoc """
  A pickup shipping method (`metadata["pickup"]`): the buyer collects the
  order, so checkout does not ask for the buyer's address. The name, the
  country and, with `shop_require_phone_at_checkout`, the phone are still
  required.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OrderEmails
  alias PhoenixKitEcommerce.ShippingMethod

  @no_address %{
    "email" => "pickup@example.com",
    "first_name" => "Pat",
    "last_name" => "Collector",
    "address_line1" => "",
    "address_line2" => "",
    "city" => "",
    "state" => "",
    "postal_code" => "",
    "country" => "EE"
  }

  setup do
    {:ok, cart} = Shop.create_cart(session_id: "pickup-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, pickup_product(), 1)

    %{cart: cart}
  end

  describe "ShippingMethod.changeset/2" do
    test "stores the flag as a real boolean and keeps the other metadata keys" do
      method = method!("Store", pickup: false)
      {:ok, method} = Shop.update_shipping_method(method, %{"metadata" => %{"note" => "kept"}})

      {:ok, flagged} = Shop.update_shipping_method(method, %{"pickup" => "true"})
      assert flagged.metadata == %{"note" => "kept", "pickup" => true}
      assert ShippingMethod.pickup?(flagged)

      {:ok, untouched} = Shop.update_shipping_method(flagged, %{"name" => "Store renamed"})
      assert ShippingMethod.pickup?(untouched)

      {:ok, cleared} = Shop.update_shipping_method(untouched, %{"pickup" => "false"})
      assert cleared.metadata == %{"note" => "kept"}
      refute ShippingMethod.pickup?(cleared)
    end

    test "pickup?/1 is false for anything but a stored true" do
      refute ShippingMethod.pickup?(nil)
      refute ShippingMethod.pickup?(%Ecto.Association.NotLoaded{})
      refute ShippingMethod.pickup?(%ShippingMethod{metadata: %{"pickup" => "true"}})
      assert ShippingMethod.pickup?(%ShippingMethod{metadata: %{"pickup" => true}})
    end

    test "a flag on a method priced by a carrier is ignored" do
      carrier = %ShippingMethod{
        metadata: %{"pickup" => true, "shipping_provider" => %{"provider" => "stub"}}
      }

      refute ShippingMethod.pickup?(carrier)
    end

    test "the flag is dropped on write for a method priced by a carrier" do
      changeset =
        ShippingMethod.changeset(%ShippingMethod{}, %{
          "name" => "Carrier",
          "price" => "0",
          "pickup" => "true",
          "metadata" => %{
            "note" => "kept",
            "shipping_provider" => %{"provider" => "stub"}
          }
        })

      metadata = Ecto.Changeset.get_field(changeset, :metadata)
      refute Map.has_key?(metadata, "pickup")
      assert metadata["note"] == "kept"

      fixed =
        ShippingMethod.changeset(%ShippingMethod{}, %{"name" => "Fixed", "pickup" => "true"})

      assert Ecto.Changeset.get_field(fixed, :metadata)["pickup"] == true
    end
  end

  describe "cart_requires_billing_address?/1" do
    test "a shippable cart needs one until a pickup method is selected", %{cart: cart} do
      assert Shop.cart_requires_billing_address?(cart)

      {:ok, courier_cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")
      assert Shop.cart_requires_billing_address?(courier_cart)

      {:ok, pickup_cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      refute Shop.cart_requires_billing_address?(pickup_cart)
    end

    test "does not trust a loaded method that is no longer the selected one", %{cart: cart} do
      {:ok, courier_cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")
      {:ok, pickup_cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert Shop.cart_requires_billing_address?(%{
               courier_cart
               | shipping_method: pickup_cart.shipping_method
             })

      refute Shop.cart_requires_billing_address?(%{
               pickup_cart
               | shipping_method: courier_cart.shipping_method
             })
    end

    test "a pickup flag on a carrier-priced method does not excuse the address", %{cart: cart} do
      method = method!("Store", pickup: true)

      carrier =
        method
        |> Ecto.Changeset.change(
          metadata: Map.put(method.metadata, "shipping_provider", %{"provider" => "stub"})
        )
        |> Repo.update!()

      assert carrier.metadata["pickup"] == true

      assert Shop.cart_requires_billing_address?(%{
               cart
               | shipping_method_uuid: carrier.uuid,
                 shipping_method: carrier
             })
    end

    test "a cart of a digital and a physical product follows the method", %{cart: cart} do
      {:ok, digital} =
        Shop.create_product(%{
          "title" => %{"en" => "Pickup Download #{System.unique_integer([:positive])}"},
          "price" => Decimal.new("5.00"),
          "status" => "active",
          "currency" => "USD",
          "product_type" => "digital",
          "requires_shipping" => false
        })

      {:ok, cart} = Shop.add_to_cart(cart, digital, 1)
      assert Shop.cart_requires_shipping?(cart)
      assert Shop.cart_requires_billing_address?(cart)

      {:ok, courier_cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")
      assert Shop.cart_requires_billing_address?(courier_cart)

      {:ok, pickup_cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      refute Shop.cart_requires_billing_address?(pickup_cart)

      assert {:ok, _order} = Shop.convert_cart_to_order(pickup_cart, billing_data: @no_address)
    end

    test "reads the method when the association is not loaded", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      refute Shop.cart_requires_billing_address?(%{
               cart
               | shipping_method: %Ecto.Association.NotLoaded{}
             })
    end
  end

  describe "convert_cart_to_order/2" do
    test "a pickup order converts without an address, and stores no blank address fields",
         %{cart: cart} do
      method = method!("Store", pickup: true, description: "Main warehouse, 9-18")
      {:ok, cart} = Shop.set_cart_shipping(cart, method, "EE")

      assert {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: @no_address)

      line = Enum.find(order.line_items, &(&1["type"] == "shipping"))
      assert line["pickup"] == true

      assert order.billing_snapshot["country"] == "EE"
      assert order.billing_snapshot["first_name"] == "Pat"

      for key <- ~w(address_line1 address_line2 city state postal_code) do
        refute Map.has_key?(order.billing_snapshot, key)
      end
    end

    test "a saved profile without an address converts, and billing prints no address parts" do
      user = fixture_user()

      {:ok, profile} =
        Billing.create_billing_profile(user, %{
          "first_name" => "Pat",
          "last_name" => "Collector",
          "email" => "saved-pickup@example.com",
          "country" => "EE"
        })

      {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
      {:ok, cart} = Shop.add_to_cart(cart, pickup_product(), 1)
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart,
                 user_uuid: user.uuid,
                 billing_profile_uuid: profile.uuid
               )

      {:ok, invoice} = order.uuid |> Billing.get_order() |> Billing.create_invoice_from_order()

      assert is_nil(invoice.billing_details["address_line1"])
      assert Billing.format_company_address(invoice.billing_details) == "Estonia"
    end

    test "an ordinary method still needs the address", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")

      assert {:error, {:billing_incomplete, missing}} =
               Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert missing == ~w(address_line1 city postal_code)
      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "a courier order's line carries the flag as false", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart, billing_data: complete_billing("EE", "pickup"))

      line = Enum.find(order.line_items, &(&1["type"] == "shipping"))
      assert line["pickup"] == false
    end

    test "a courier order keeps its address and drops only the blank optional fields",
         %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")

      data =
        "EE"
        |> complete_billing("pickup")
        |> Map.merge(%{"address_line2" => "", "state" => "", "phone" => ""})

      assert {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data)

      for key <- ~w(address_line1 city postal_code country first_name email) do
        assert is_binary(order.billing_snapshot[key]) and order.billing_snapshot[key] != "",
               "#{key} is missing"
      end

      for key <- ~w(address_line2 state phone) do
        refute Map.has_key?(order.billing_snapshot, key), "#{key} is stored blank"
      end
    end

    test "a pickup order still needs the name and the country", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      data = Map.merge(@no_address, %{"first_name" => "", "country" => ""})

      assert {:error, {:billing_incomplete, ["name", "country"]}} =
               Shop.convert_cart_to_order(cart, billing_data: data)
    end

    test "a pickup order still needs the phone when the shop requires one", %{cart: cart} do
      Settings.update_boolean_setting_with_module("shop_require_phone_at_checkout", true, "shop")

      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert {:error, {:billing_incomplete, ["phone"]}} =
               Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert {:ok, _order} =
               Shop.convert_cart_to_order(cart,
                 billing_data: Map.put(@no_address, "phone", "+3725555555")
               )
    end

    test "the address rule and the order line read the method once, even when it changes mid-conversion",
         %{cart: cart} do
      method = method!("Store", pickup: true)
      {:ok, cart} = Shop.set_cart_shipping(cart, method, "EE")

      # An admin unticking "Pickup" while this conversion runs: the trigger
      # below flips the flag on the cart UPDATE that follows the billing
      # rule's read of the method, before the cart is reloaded for the order
      # line. The rule decided from the method as it was, so the line must be
      # built from that same read - an order with no address whose line says
      # it is not a pickup is the inconsistency this guards against.
      flip_pickup_mid_conversion!(cart, method)

      assert {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: @no_address)

      line = Enum.find(order.line_items, &(&1["type"] == "shipping"))
      assert line["pickup"] == true
    end
  end

  describe "the shop's order email" do
    test "shows no address when the buyer gave only the country", %{cart: cart} do
      {:ok, _} = OrderEmails.set_shop_recipients("shop@example.com")
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert :ok = OrderEmails.deliver("shop", Billing.get_order(order.uuid))
      mail = shop_mail!()

      assert mail.text_body =~ "Pat Collector"
      refute mail.text_body =~ "Address:"
      refute mail.html_body =~ "Address:"
    end

    # The conversion writes `"pickup"` and `"method_name"` on the line; the
    # delivery line reads both.
    test "names the pickup once and says where to collect the order, not the buyer's address",
         %{cart: cart} do
      {:ok, _} = OrderEmails.set_shop_recipients("shop@example.com")
      method = method!("Store", pickup: true, description: "Example Street 5, Mon-Fri 9-18")
      {:ok, cart} = Shop.set_cart_shipping(cart, method, "EE")
      data = Map.merge(@no_address, %{"address_line1" => "Pikk 1", "city" => "Tartu"})
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data)

      assert :ok = OrderEmails.deliver("shop", Billing.get_order(order.uuid))
      mail = shop_mail!()

      assert mail.text_body =~ "Delivery: #{method.name} — Example Street 5, Mon-Fri 9-18"
      refute mail.text_body =~ "Delivery: Shipping:"
      refute mail.text_body =~ "#{method.name} — Pikk 1"
      assert mail.text_body =~ "Address: Pikk 1, Tartu, EE"
      assert length(String.split(mail.text_body, "Example Street 5")) == 2
    end

    test "still shows an address that has more than the country", %{cart: cart} do
      {:ok, _} = OrderEmails.set_shop_recipients("shop@example.com")
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      data = Map.merge(@no_address, %{"city" => "Tartu"})
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data)

      assert :ok = OrderEmails.deliver("shop", Billing.get_order(order.uuid))
      mail = shop_mail!()

      assert mail.text_body =~ "Address: Tartu, EE"
    end
  end

  # The guest's account confirmation is mailed too; the shop's goes to its
  # own address.
  defp shop_mail! do
    receive do
      {:email, %{to: to} = mail} ->
        if Enum.any?(to, &match?({_, "shop@example.com"}, &1)), do: mail, else: shop_mail!()
    after
      0 -> flunk("the shop's email was not sent")
    end
  end

  # Flips the method's pickup flag on the first cart UPDATE that keeps the
  # status "converting": after `validate_billing_completeness/2` has read the
  # method, before the cart is reloaded for the order line - the window an
  # admin edit of the method row opens. The DDL rolls back with the test's
  # transaction, as the deadlock trigger of `ClaimControllerTest` does.
  defp flip_pickup_mid_conversion!(cart, method) do
    Repo.query!("""
    CREATE FUNCTION pk_test_flip_pickup() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE phoenix_kit_shop_shipping_methods
         SET metadata = jsonb_set(metadata, '{pickup}', 'false'::jsonb)
       WHERE uuid = '#{method.uuid}';
      RETURN NEW;
    END
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER pk_test_flip_pickup AFTER UPDATE ON phoenix_kit_shop_carts
    FOR EACH ROW
    WHEN (OLD.status = 'converting' AND NEW.status = 'converting' AND NEW.uuid = '#{cart.uuid}')
    EXECUTE FUNCTION pk_test_flip_pickup()
    """)
  end

  defp pickup_product do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Pickup Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    product
  end

  defp method!(name, opts) do
    attrs = %{
      "name" => "#{name} #{System.unique_integer([:positive])}",
      "price" => Keyword.get(opts, :price, "0"),
      "description" => Keyword.get(opts, :description),
      "pickup" => Keyword.get(opts, :pickup, false),
      "active" => true
    }

    {:ok, method} = Shop.create_shipping_method(attrs)
    method
  end
end
