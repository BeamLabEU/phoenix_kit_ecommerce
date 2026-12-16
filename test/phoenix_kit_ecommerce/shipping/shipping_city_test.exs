defmodule PhoenixKitEcommerce.Shipping.ShippingCityTest do
  @moduledoc """
  The city of the order: what `set_cart_shipping_city/2` stores and refuses,
  what a picked place adds to it, what keeps it (a method or service switch, a
  dropped quote) and what clears it (the shopper, another country), and that
  no carrier is asked for any of it.
  """

  # Changes the application env (provider registry).
  use PhoenixKitEcommerce.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.API.CartView
  alias PhoenixKitEcommerce.{Cart, Events}

  alias PhoenixKitEcommerce.Shipping.{
    CartQuote,
    Destination,
    DestinationSuggestion,
    Locality,
    PickupPoint,
    Service
  }

  alias PhoenixKitEcommerce.Test.Repo
  alias PhoenixKitEcommerce.Test.Shipping.{CountryProvider, StubProvider}

  @tallinn %Locality{id: "T1", name: "Tallinn"}
  @tartu %Locality{id: "T2", name: "Tartu"}

  @services [
    %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
    %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search},
    %Service{key: "courier", label: "Courier", destination: :address, lookup: :manual}
  ]

  setup do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)

    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [
      StubProvider,
      CountryProvider
    ])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)
    end)

    StubProvider.put(%{services: @services, notify: self()})
    :ok
  end

  describe "set_cart_shipping_city/2" do
    test "stores the trimmed city for the cart's country and announces it" do
      cart = cart_with!(method!())
      Events.subscribe_to_session_cart(cart.session_id)

      assert {:ok, updated} = Shop.set_cart_shipping_city(cart, "  Tallinn \t")

      assert updated.metadata["shipping_city"] == %{"name" => "Tallinn", "country" => "EE"}
      assert Shop.cart_shipping_city(updated) == "Tallinn"
      assert Shop.cart_shipping_city(reload(cart)) == "Tallinn"
      assert is_list(updated.items)
      assert_receive {:shipping_selected, %Cart{uuid: uuid}}
      assert uuid == cart.uuid
    end

    test "nil or a blank text clears it" do
      cart = cart_with!(method!())

      for blank <- [nil, "", "   "] do
        {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
        assert {:ok, cleared} = Shop.set_cart_shipping_city(cart, blank)
        refute Map.has_key?(cleared.metadata, "shipping_city")
        assert Shop.cart_shipping_city(reload(cart)) == nil
      end
    end

    test "takes 64 characters and refuses more" do
      cart = cart_with!(method!())
      long = String.duplicate("a", 64)

      assert {:ok, _} = Shop.set_cart_shipping_city(cart, long)
      assert Shop.cart_shipping_city(reload(cart)) == long

      assert {:error, :invalid_destination} =
               Shop.set_cart_shipping_city(cart, long <> "b")

      assert Shop.cart_shipping_city(reload(cart)) == long
    end

    test "refuses what is not the name of a place, writing nothing" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tartu")

      for garbage <- ["!!!", "--", "Tal\nlinn", "Tal\u0000linn", <<0xFF, 0xFE>>, 42, %{}, ["x"]] do
        assert {:error, :invalid_destination} = Shop.set_cart_shipping_city(cart, garbage)
      end

      assert reload(cart).metadata["shipping_city"] == %{"name" => "Tartu", "country" => "EE"}
    end

    test "takes names in any script, with digits and punctuation" do
      cart = cart_with!(method!())

      for name <- ["Київ", "Dublin 2", "Saint-Étienne", "Rīga"] do
        assert {:ok, updated} = Shop.set_cart_shipping_city(cart, name)
        assert Shop.cart_shipping_city(updated) == name
      end
    end

    test "a cart that is no longer active is refused" do
      cart = cart_with!(method!())
      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [status: "converted"])

      assert {:error, :cart_not_active} = Shop.set_cart_shipping_city(cart, "Tallinn")
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "the same city again writes nothing and tells nobody" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      Events.subscribe_to_session_cart(cart.session_id)
      before = reload(cart)

      assert {:ok, same} = Shop.set_cart_shipping_city(cart, " Tallinn ")
      refute_receive {:shipping_selected, _}, 100
      assert reload(cart).updated_at == before.updated_at
      assert same.metadata == before.metadata

      # Clearing a cart without a city is nothing either.
      {:ok, cart} = Shop.set_cart_shipping_city(cart, nil)
      assert_receive {:shipping_selected, _}
      assert {:ok, _} = Shop.set_cart_shipping_city(cart, nil)
      refute_receive {:shipping_selected, _}, 100
    end

    test "asks no carrier and runs no provider code" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      {:ok, cart} = Shop.quote_cart_shipping(cart)
      flush_stub_calls()

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tartu")
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, _cart} = Shop.set_cart_shipping_city(cart, nil)

      refute_received {:stub_called, _operation, _args}
    end

    test "a place in another city goes with its quote; the service choice stays" do
      cart = cart_with!(method!(%{"services" => ["branch", "locker"]}))
      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      {:ok, cart} = Shop.quote_cart_shipping(cart)
      assert CartQuote.stored(cart.metadata)

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tartu")

      assert Shop.cart_shipping_destination(cart) == nil
      assert CartQuote.stored(cart.metadata) == nil
      assert cart.metadata["shipping_service"] == "locker"
      assert Shop.shipping_quote_status(cart) == :needs_destination
    end

    test "a place in the same city, spelled otherwise, stays with its quote" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      {:ok, cart} = Shop.quote_cart_shipping(cart)

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "TALLINN")

      assert %PickupPoint{id: "P1"} = Shop.cart_shipping_destination(cart).pickup_point
      assert Shop.shipping_quote_status(cart) == :ok
      assert Shop.cart_shipping_city(cart) == "TALLINN"
    end

    test "a place whose provider name holds invisible characters is in the same city" do
      cart = cart_with!(method!())
      shy = %Locality{id: "T1", name: "Tal\u00ADlinn"}
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", shy))

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      assert %PickupPoint{id: "P1"} = Shop.cart_shipping_destination(cart).pickup_point
    end

    test "a city typed in a tab whose cart moved to another country is refused" do
      cart = cart_with!(method!())
      {:ok, _other_tab} = Shop.set_cart_shipping_country(cart, "LV")

      assert {:error, :stale} = Shop.set_cart_shipping_city(cart, "Tallinn")
      refute Map.has_key?(reload(cart).metadata, "shipping_city")

      # The cart as it is now takes it, for its own country.
      assert {:ok, cart} = Shop.set_cart_shipping_city(reload(cart), "Riga")
      assert cart.metadata["shipping_city"] == %{"name" => "Riga", "country" => "LV"}
    end

    test "clearing the city takes the place in that city off the cart, not one elsewhere" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))

      {:ok, cart} = Shop.set_cart_shipping_city(cart, nil)
      assert Shop.cart_shipping_destination(cart) == nil

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P2", @tartu))

      {:ok, cart} = Shop.set_cart_shipping_city(cart, nil)
      assert %PickupPoint{id: "P2"} = Shop.cart_shipping_destination(cart).pickup_point
    end
  end

  describe "what set_cart_shipping_city/2 reads as a city" do
    test "collapses inner runs of whitespace, no-break spaces included" do
      cart = cart_with!(method!())

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "  Saint \u00A0  Petersburg ")
      assert Shop.cart_shipping_city(cart) == "Saint Petersburg"
    end

    test "removes soft hyphens, zero-width characters, direction marks and BOMs" do
      cart = cart_with!(method!())

      for char <- ~w(00AD 200B 200C 200D 200E 200F 2060 FEFF) do
        text = "Tal" <> <<String.to_integer(char, 16)::utf8>> <> "linn"

        assert {:ok, updated} = Shop.set_cart_shipping_city(cart, text), "U+#{char} was refused"
        assert updated.metadata["shipping_city"]["name"] == "Tallinn", "U+#{char} was kept"
      end
    end

    test "refuses bidi overrides and isolates, other format characters, line separators" do
      cart = cart_with!(method!())

      for char <- ~w(202A 202B 202C 202D 202E 2066 2067 2068 2069 061C 2028 2029) do
        text = "Tal" <> <<String.to_integer(char, 16)::utf8>> <> "linn"

        assert {:error, :invalid_destination} = Shop.set_cart_shipping_city(cart, text),
               "U+#{char} was taken"
      end

      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "trims surrounding whitespace, line breaks and line separators included" do
      cart = cart_with!(method!())

      for char <- ~w(0009 000A 0085 2028 2029) do
        text = "Tallinn" <> <<String.to_integer(char, 16)::utf8>>

        assert {:ok, updated} = Shop.set_cart_shipping_city(cart, text), "U+#{char} was refused"
        assert updated.metadata["shipping_city"]["name"] == "Tallinn", "U+#{char} was kept"
      end
    end

    test "refuses a text over 256 bytes, even one letter with thousands of marks" do
      cart = cart_with!(method!())
      zalgo = "a" <> String.duplicate("\u0301", 3000)
      assert String.length(zalgo) == 1

      assert {:error, :invalid_destination} = Shop.set_cart_shipping_city(cart, zalgo)

      # 64 letters of 4 bytes are the most it reads.
      wide = String.duplicate("𝔸", 64)
      assert byte_size(wide) == 256
      assert {:ok, _} = Shop.set_cart_shipping_city(cart, wide)
      assert {:error, :invalid_destination} = Shop.set_cart_shipping_city(cart, wide <> " ")
    end
  end

  describe "what keeps the city" do
    test "a switch to a method of another provider drops the place, not the city" do
      a = method!()
      b = method!(%{"provider" => "country_stub"})
      cart = cart_with!(a)
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))

      {:ok, cart} = Shop.set_cart_shipping(cart, b, "EE")

      assert Shop.cart_shipping_destination(cart) == nil
      assert Shop.cart_shipping_city(cart) == "Tallinn"

      # And back: still there.
      {:ok, cart} = Shop.set_cart_shipping(cart, a, "EE")
      assert Shop.cart_shipping_city(reload(cart)) == "Tallinn"
    end

    test "a dropped quote, a service switch and a cleared method keep it" do
      cart = cart_with!(method!(%{"services" => ["branch", "locker"]}))
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      {:ok, cart} = Shop.quote_cart_shipping(cart)

      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P2", @tallinn))
      assert Shop.cart_shipping_city(cart) == "Tallinn"

      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")
      assert Shop.cart_shipping_city(cart) == "Tallinn"

      {:ok, cart} = Shop.clear_cart_shipping(cart)
      assert Shop.cart_shipping_city(reload(cart)) == "Tallinn"
    end

    test "the cart page's method switch, which forgets the country, keeps it" do
      a = method!()
      b = method!(%{"provider" => "country_stub"})
      cart = cart_with!(a)
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} = Shop.set_cart_shipping(cart, b, nil)

      assert cart.shipping_country == nil
      assert Shop.cart_shipping_city(cart) == "Tallinn"

      # Back to that country: still its city.
      {:ok, cart} = Shop.set_cart_shipping_country(cart, "EE")
      assert Shop.cart_shipping_city(cart) == "Tallinn"
    end
  end

  describe "the country of the cart" do
    test "another country clears a city given for the first" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      assert {:ok, cart} = Shop.set_cart_shipping_country(cart, "LV")

      assert Shop.cart_shipping_city(cart) == nil
      refute Map.has_key?(reload(cart).metadata, "shipping_city")

      # Coming back does not bring it back.
      {:ok, cart} = Shop.set_cart_shipping_country(cart, "EE")
      assert Shop.cart_shipping_city(cart) == nil
    end

    test "a method chosen for another country clears it too" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} = Shop.set_cart_shipping(cart, method!(), "lv")

      assert Shop.cart_shipping_city(reload(cart)) == nil
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "the same country keeps it" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} = Shop.set_cart_shipping_country(cart, "ee")
      assert Shop.cart_shipping_city(reload(cart)) == "Tallinn"
    end

    test "a city given while the cart had no country is kept for the first one it gets" do
      cart = cart_with!(method!(), nil)
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      assert reload(cart).metadata["shipping_city"] == %{"name" => "Tallinn", "country" => nil}

      {:ok, cart} = Shop.set_cart_shipping_country(cart, "EE")
      assert reload(cart).metadata["shipping_city"] == %{"name" => "Tallinn", "country" => "EE"}

      {:ok, cart} = Shop.set_cart_shipping_country(cart, "LV")
      assert Shop.cart_shipping_city(cart) == nil
    end

    test "a stored city of another country is not in effect" do
      cart = cart_with!(method!())

      metadata = %{"shipping_city" => %{"name" => "Riga", "country" => "LV"}}
      assert Shop.cart_shipping_city(%{cart | metadata: metadata}) == nil

      assert Shop.cart_shipping_city(%{cart | metadata: metadata, shipping_country: "LV"}) ==
               "Riga"

      assert Shop.cart_shipping_city(%{cart | metadata: metadata, shipping_country: nil}) ==
               "Riga"
    end

    test "the country write still answers like before" do
      cart = cart_with!(method!())

      assert {:ok, %Cart{shipping_country: "FR"}} = Shop.set_cart_shipping_country(cart, "fr")
      assert {:ok, %Cart{shipping_country: nil}} = Shop.set_cart_shipping_country(cart, nil)
    end
  end

  describe "sources: typed, picked, billing" do
    test "a picked place makes its city the city of the order" do
      cart = cart_with!(method!())

      {:ok, cart} = Shop.pick_shipping_destination(cart, %Destination{locality: @tartu})

      assert Shop.cart_shipping_city(cart) == "Tartu"
      assert Shop.cart_shipping_destination(cart).locality.id == "T2"
    end

    test "a picked place in the city typed keeps the typed spelling" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "tallinn")

      {:ok, cart} = Shop.pick_shipping_destination(cart, point("P1", @tallinn))

      assert Shop.cart_shipping_city(cart) == "tallinn"
    end

    test "a place picked in another city than the one typed is the newer choice" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} = Shop.pick_shipping_destination(cart, point("P2", @tartu))

      assert Shop.cart_shipping_city(cart) == "Tartu"
    end

    test "a place in the city typed, named with more words, keeps the typed spelling" do
      cart = cart_with!(method!())

      for typed <- ["Pärnu", "parnu", " PÄRNU "] do
        {:ok, cart} = Shop.set_cart_shipping_city(cart, typed)

        {:ok, cart} =
          Shop.pick_shipping_destination(cart, point("P1", %Locality{name: "Pärnu linn"}))

        assert Shop.cart_shipping_city(cart) == String.trim(typed)
        {:ok, _} = Shop.set_cart_shipping_destination(cart, nil)
      end
    end

    test "a place in the city the page showed, named with more words, keeps that spelling" do
      # Nothing typed: the field shows the billing city, which the picker
      # passes as `shown_city`. The provider's "Pärnu linn" must not become
      # what the next method searches by, nor cost it the billing address.
      billing = %DestinationSuggestion{city: "Pärnu", street: "Pikk", house: "1"}
      cart = cart_with!(method!())

      {:ok, cart} =
        Shop.pick_shipping_destination(cart, point("P1", %Locality{name: "Pärnu linn"}),
          shown_city: billing.city
        )

      assert Shop.cart_shipping_city(cart) == "Pärnu"
      assert Shop.cart_shipping_destination(cart).locality.name == "Pärnu linn"

      assert %DestinationSuggestion{city: "Pärnu", street: "Pikk", house: "1"} =
               DestinationSuggestion.with_city(billing, Shop.cart_shipping_city(cart))
    end

    test "a place in another city than the one the page showed is the provider's own name" do
      for shown <- ["Tartu", "Pärnu linn keskus", "", "!!!", nil, 42] do
        cart = cart_with!(method!())

        {:ok, cart} =
          Shop.pick_shipping_destination(cart, point("P1", %Locality{name: "Pärnu linn"}),
            shown_city: shown
          )

        assert Shop.cart_shipping_city(cart) == "Pärnu linn"
      end
    end

    test "the city the shopper typed wins over the one the page showed" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} =
        Shop.pick_shipping_destination(cart, point("P2", %Locality{name: "Tartu linn"}),
          shown_city: "Tartu"
        )

      assert Shop.cart_shipping_city(cart) == "Tartu"
    end

    test "a place whose name is shorter, or only starts like the typed word, is a new city" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Pärnu linn")

      {:ok, cart} = Shop.pick_shipping_destination(cart, point("P1", %Locality{name: "Pärnu"}))
      assert Shop.cart_shipping_city(cart) == "Pärnu"

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} =
        Shop.pick_shipping_destination(cart, point("P2", %Locality{name: "Tallinna linn"}))

      assert Shop.cart_shipping_city(cart) == "Tallinna linn"
    end

    test "typing the city of the place, in fewer words, keeps the place" do
      cart = cart_with!(method!())

      {:ok, cart} =
        Shop.set_cart_shipping_destination(cart, point("P1", %Locality{name: "Pärnu linn"}))

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Parnu")
      assert %PickupPoint{id: "P1"} = Shop.cart_shipping_destination(cart).pickup_point

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Pärnu linn kesklinn")
      assert Shop.cart_shipping_destination(cart) == nil
    end

    test "set_cart_shipping_destination/2 leaves the city of the order alone" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P2", @tartu))

      assert Shop.cart_shipping_city(cart) == "Tallinn"
    end

    test "a typed-in place (no locality id) counts as picked" do
      method = method!(%{"service" => "courier", "services" => ["courier"]})
      cart = cart_with!(method)

      {:ok, cart} =
        Shop.pick_shipping_destination(cart, %Destination{
          locality: %Locality{name: "Pärnu"},
          address: %PhoenixKitEcommerce.Shipping.Address{street: "Rüütli", house: "1"}
        })

      assert Shop.cart_shipping_city(cart) == "Pärnu"
    end

    test "the billing suggestion's automatic write never touches the city" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "TALLINN")

      {:ok, cart} = Shop.update_suggested_shipping_city(cart, @tallinn)

      assert Shop.cart_shipping_city(cart) == "TALLINN"
      assert CartQuote.suggested?(cart.metadata)

      # Nor does one onto a cart without a city of its own.
      fresh = cart_with!(method!())
      {:ok, fresh} = Shop.update_suggested_shipping_city(fresh, @tartu)
      assert Shop.cart_shipping_city(fresh) == nil
    end

    test "a place the picker picked for a cart that moved on is refused" do
      a = method!()
      cart = cart_with!(a)

      # Another tab switched the method meanwhile.
      {:ok, _moved} = Shop.set_cart_shipping(cart, method!(%{"provider" => "country_stub"}), "EE")

      assert {:error, :stale} = Shop.pick_shipping_destination(cart, point("P1", @tallinn))
      assert Shop.cart_shipping_destination(reload(cart)) == nil
      assert Shop.cart_shipping_city(reload(cart)) == nil

      # Another tab chose another service meanwhile.
      cart = cart_with!(method!(%{"services" => ["branch", "locker"]}))
      {:ok, _moved} = Shop.set_cart_shipping_service(cart, "locker")

      assert {:error, :stale} = Shop.pick_shipping_destination(cart, point("P1", @tallinn))

      # The country changed meanwhile.
      cart = cart_with!(method!())
      {:ok, _moved} = Shop.set_cart_shipping_country(cart, "LV")

      assert {:error, :stale} = Shop.pick_shipping_destination(cart, point("P1", @tallinn))
    end
  end

  describe "a place never reaches another provider's method" do
    test "a place stored while the cart had no method is not kept by the first selection" do
      {:ok, cart} = Shop.create_cart(session_id: "pc-#{System.unique_integer([:positive])}")
      {:ok, cart} = Shop.add_to_cart(cart, product!(), 1)
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))

      {:ok, cart} = Shop.set_cart_shipping(cart, method!(), "EE")

      assert Shop.cart_shipping_destination(cart) == nil
      assert Shop.cart_shipping_city(cart) == "Tallinn"
    end

    test "nor is one stored for a method that no longer exists" do
      a = method!()
      cart = cart_with!(a)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      {:ok, _} = Shop.delete_shipping_method(a)
      # The foreign key forgets the method: this is the cart with no method.
      assert reload(cart).shipping_method_uuid == nil

      {:ok, cart} = Shop.set_cart_shipping(reload(cart), method!(), "EE")

      assert Shop.cart_shipping_destination(cart) == nil
    end

    test "a method with the same provider and services keeps the place, as before" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))

      {:ok, cart} = Shop.set_cart_shipping(cart, method!(), "EE")

      assert %PickupPoint{id: "P1"} = Shop.cart_shipping_destination(cart).pickup_point
    end
  end

  describe "the picker's automatic choice" do
    test "made for an older city of the order is refused" do
      cart = cart_with!(method!())
      # The picker of this tab resolves Tallinn; another tab names Tartu.
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, _other_tab} = Shop.set_cart_shipping_city(cart, "Tartu")

      assert {:error, :invalid_destination} = Shop.update_suggested_shipping_city(cart, @tallinn)
      assert Shop.cart_shipping_destination(reload(cart)) == nil

      # The new city's own resolution is stored, in any spelling of it.
      assert {:ok, cart} =
               Shop.update_suggested_shipping_city(reload(cart), %Locality{
                 id: "T2",
                 name: "TARTU linn"
               })

      assert Shop.cart_shipping_destination(cart).locality.id == "T2"
    end

    test "is refused for a cart that moved to another method or service meanwhile" do
      cart = cart_with!(method!())
      {:ok, _moved} = Shop.set_cart_shipping(cart, method!(%{"provider" => "country_stub"}), "EE")

      assert {:error, :invalid_destination} = Shop.update_suggested_shipping_city(cart, @tallinn)
      assert Shop.cart_shipping_destination(reload(cart)) == nil

      cart = cart_with!(method!(%{"services" => ["branch", "locker"]}))
      {:ok, _moved} = Shop.set_cart_shipping_service(cart, "locker")

      assert {:error, :invalid_destination} = Shop.update_suggested_shipping_city(cart, @tallinn)
      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "is stored for the city of the order whatever invisible characters its name holds" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")

      assert {:ok, cart} =
               Shop.update_suggested_shipping_city(cart, %Locality{
                 id: "T1",
                 name: "Tal\u200Blinn"
               })

      assert %Locality{id: "T1"} = Shop.cart_shipping_destination(cart).locality
    end

    test "is stored for the cart the picker showed" do
      cart = cart_with!(method!())

      assert {:ok, cart} = Shop.update_suggested_shipping_city(cart, @tallinn)
      assert %Locality{id: "T1"} = Shop.cart_shipping_destination(cart).locality
    end
  end

  describe "DestinationSuggestion.with_city/2" do
    @billing %DestinationSuggestion{
      city: "Tallinn",
      street: "Pikk",
      house: "1",
      postcode: "10123"
    }

    test "no city of the shopper's: the billing suggestion as it is" do
      assert DestinationSuggestion.with_city(@billing, nil) == @billing
      assert DestinationSuggestion.with_city(nil, nil) == nil
      assert @billing.city_source == :billing
    end

    test "the billing city spelled otherwise keeps the billing address beside it" do
      assert %DestinationSuggestion{
               city: "TALLINN",
               street: "Pikk",
               house: "1",
               postcode: "10123",
               city_source: :shopper
             } = DestinationSuggestion.with_city(@billing, "TALLINN")
    end

    test "another city is offered alone: the billing street is not in it" do
      assert DestinationSuggestion.with_city(@billing, "Tartu") ==
               %DestinationSuggestion{city: "Tartu", city_source: :shopper}

      assert DestinationSuggestion.with_city(nil, "Tartu") ==
               %DestinationSuggestion{city: "Tartu", city_source: :shopper}
    end
  end

  describe "a town whose name holds another town's name" do
    test "typing Narva drops a stored Narva-Jõesuu point and its quote" do
      cart = cart_with!(method!())

      {:ok, cart} =
        Shop.set_cart_shipping_destination(cart, point("P1", %Locality{name: "Narva-Jõesuu"}))

      {:ok, cart} = Shop.quote_cart_shipping(cart)
      assert CartQuote.stored(cart.metadata)

      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Narva")

      assert Shop.cart_shipping_destination(cart) == nil
      assert CartQuote.stored(cart.metadata) == nil
    end

    test "picking Narva-Jõesuu under the city Narva makes Narva-Jõesuu the city" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Narva")

      {:ok, cart} =
        Shop.pick_shipping_destination(cart, point("P1", %Locality{name: "Narva-Jõesuu"}))

      assert Shop.cart_shipping_city(cart) == "Narva-Jõesuu"
    end
  end

  describe "DestinationSuggestion.names_city?/2" do
    test "whole words: a hyphenated name is one word, more words follow a city" do
      for {name, city} <- [
            {"Narva-Jõesuu", "Narva"},
            {"Pärnu-Jaagupi", "Pärnu"},
            {"Kohtla-Järve", "Kohtla"},
            {"Ленінськ-Кузнецький", "Ленінськ"}
          ] do
        refute DestinationSuggestion.names_city?(name, city), "#{name} named #{city}"
        refute DestinationSuggestion.names_city?(city, name), "#{city} named #{name}"
      end

      assert DestinationSuggestion.names_city?("Pärnu linn", "Pärnu")
      assert DestinationSuggestion.names_city?("Narva-Jõesuu linn", "narva-joesuu")
      assert DestinationSuggestion.names_city?("Київ  місто", "КИЇВ")
      refute DestinationSuggestion.names_city?("Київ", "Київ місто")
    end

    test "the same city, or the city followed by more words" do
      assert DestinationSuggestion.names_city?("Pärnu", "parnu")
      assert DestinationSuggestion.names_city?("Pärnu linn", "Parnu")
      assert DestinationSuggestion.names_city?("Київ", "КИЇВ")
    end

    test "not a shorter name, a part of a word, or nothing" do
      refute DestinationSuggestion.names_city?("Pärnu", "Pärnu linn")
      refute DestinationSuggestion.names_city?("Tallinna linn", "Tallinn")
      refute DestinationSuggestion.names_city?("Tartumaa", "Tartu")
      refute DestinationSuggestion.names_city?("Tartu", "!!")
      refute DestinationSuggestion.names_city?("Tartu", nil)
      refute DestinationSuggestion.names_city?(nil, "Tartu")
    end
  end

  describe "a cart that had no method" do
    test "auto selection keeps the city, not a place stored without a method" do
      {:ok, cart} = Shop.create_cart(session_id: "pc-#{System.unique_integer([:positive])}")
      {:ok, cart} = Shop.add_to_cart(cart, product!(), 1)
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, point("P1", @tallinn))
      method = method!()

      # Before this change the place was kept; nothing says which provider found it.
      {:ok, cart} = Shop.auto_select_shipping_method(reload(cart), [method])

      assert cart.shipping_method_uuid == method.uuid
      assert Shop.cart_shipping_destination(cart) == nil
      assert Shop.cart_shipping_city(cart) == "Tallinn"
    end
  end

  describe "the order" do
    test "does not carry the city of the order; nor does the cart API's view" do
      cart = cart_with!(method!())
      {:ok, cart} = Shop.set_cart_shipping_city(cart, "Tallinn")
      {:ok, cart} = Shop.pick_shipping_destination(cart, point("P1", @tallinn))
      {:ok, cart} = Shop.quote_cart_shipping(cart)

      refute inspect(CartView.build(reload(cart))) =~ "shipping_city"

      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: complete_billing("EE"))

      refute Map.has_key?(order.metadata, "shipping_city")
      assert order.metadata["shipping_destination"]["pickup_point"]["id"] == "P1"
    end
  end

  describe "shipping_service_in_effect/2" do
    test "the shopper's choice for the cart's method, the default of another" do
      selected = method!(%{"services" => ["branch", "locker"]})
      other = method!(%{"service" => "courier", "services" => ["courier"]})
      cart = cart_with!(selected)
      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")

      assert {:ok, %Service{key: "locker"}} = Shop.shipping_service_in_effect(cart, selected)
      assert {:ok, %Service{key: "courier"}} = Shop.shipping_service_in_effect(cart, other)
    end

    test "a method that is not carrier-priced has none" do
      {:ok, fixed} =
        Shop.create_shipping_method(%{"name" => "Fixed", "price" => "3.00", "active" => true})

      cart = cart_with!(method!())
      flush_stub_calls()

      assert {:ok, nil} = Shop.shipping_service_in_effect(cart, fixed)
      refute_received {:stub_called, _operation, _args}
    end
  end

  # -- helpers ------------------------------------------------------------

  defp flush_stub_calls do
    receive do
      {:stub_called, _operation, _args} -> flush_stub_calls()
    after
      0 -> :ok
    end
  end

  defp product! do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "City Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    product
  end

  defp method!(block \\ %{}) do
    provider =
      Map.merge(
        %{
          "provider" => "stub",
          "service" => "branch",
          "services" => ["branch"],
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Tallinn"}},
          "pricing" => %{"markup_percent" => "0", "markup_fixed" => "0", "round_to" => "1"}
        },
        block
      )

    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Carrier #{System.unique_integer([:positive])}",
        "price" => "7.00",
        "active" => true,
        "shipping_provider" => provider
      })

    method
  end

  defp cart_with!(method, country \\ "EE") do
    {:ok, cart} = Shop.create_cart(session_id: "pc-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product!(), 1)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, country)
    cart
  end

  defp point(id, locality),
    do: %Destination{locality: locality, pickup_point: %PickupPoint{id: id, name: "Point #{id}"}}

  defp reload(cart), do: Shop.get_cart!(cart.uuid)
end
