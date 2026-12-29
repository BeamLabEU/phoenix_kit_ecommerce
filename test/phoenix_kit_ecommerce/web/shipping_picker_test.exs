defmodule PhoenixKitEcommerce.Web.ShippingPickerTest do
  @moduledoc """
  The shipping destination picker and everything around it: the cart page and
  the checkout with a carrier-priced method, the quote it shows, the checkout
  review and the confirmation page.

  Providers are the `StubProvider`, registered through the application env
  (restored on exit), so this file does not run async.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.Shipping.{Address, Destination, Locality, PickupPoint, Quote, Service}
  alias PhoenixKitEcommerce.Test.FakeProviders
  alias PhoenixKitEcommerce.Test.Repo
  alias PhoenixKitEcommerce.Test.Shipping.StubProvider
  alias PhoenixKitEcommerce.Web.Components.ShippingDestinationPicker

  defmodule RejectingProvider do
    @moduledoc false
    @behaviour PhoenixKitEcommerce.Shipping.Provider

    alias PhoenixKitEcommerce.Shipping.{Quote, Service}

    @impl true
    def key, do: "rejecting"
    @impl true
    def label, do: "Rejecting"
    @impl true
    def services(_ctx) do
      [%Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :manual}]
    end

    @impl true
    def settings_fields, do: []
    @impl true
    def quote(_request, ctx), do: {:ok, %Quote{amount: Decimal.new(20), currency: ctx.currency}}

    @impl true
    def validate_destination(%{pickup_point: %{id: "00000"}}, _service, _ctx),
      do: {:error, "no such branch"}

    def validate_destination(_destination, _service, _ctx), do: :ok
  end

  @springfield %Locality{id: "L1", name: "Springfield", region: "Springfield region"}
  @kyiv %Locality{id: "L2", name: "Kyiv", region: "Kyiv region"}

  setup do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)
    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [StubProvider])
    # No pause between two lookups unless a test is about it.
    Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 0)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)

      Application.delete_env(:phoenix_kit_ecommerce, :shipping_lookup_interval)
    end)

    PhoenixKit.Settings.update_setting_with_module(
      "shop_shipping_selection_position",
      "cart",
      "shop"
    )

    stub!()
    :ok
  end

  # -- the cart page ----------------------------------------------------

  describe "cart page: a pickup point found by search" do
    test "search the city, pick it, find a point, pick it: the quote is shown", %{conn: conn} do
      {conn, cart, method} = cart_session(conn)

      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, "#shipping-picker-#{method.uuid}")
      assert has_element?(view, ps("locality-input"))
      refute has_element?(view, ps("quote"))

      # Typing in the city input searches the carrier (debounced in the browser).
      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)

      assert has_element?(view, "#{ps("locality-results")} #{ps("locality-option-L1")}")

      view |> element(ps("locality-option-L1")) |> render_click()
      settle(view)

      # The city is on the cart, the points of the city are listed.
      assert %Destination{locality: %Locality{id: "L1"}} =
               cart |> reload() |> Shop.cart_shipping_destination()

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("points")} #{ps("point-P1")}")
      assert has_element?(view, "#{ps("points")} #{ps("point-P2")}")

      # The filter narrows the list.
      view |> form(ps("points-form"), %{"q" => "locker"}) |> render_change()
      settle(view)

      refute has_element?(view, ps("point-P1"))
      assert has_element?(view, ps("point-P2"))

      view |> element(ps("point-P2")) |> render_click()
      settle(view)

      assert has_element?(view, ps("destination-summary"), "Springfield")
      assert has_element?(view, ps("destination-summary"), "Locker 2")
      refute has_element?(view, ps("editor"))

      assert has_element?(view, ps("quote-price"), "100")
      assert has_element?(view, ps("quote-eta"))
      assert has_element?(view, ps("quote-cod-fee"), "20")
      refute has_element?(view, ps("quote-fallback"))
      refute has_element?(view, ps("quote-unavailable"))

      # The page totals followed the quote (the parent heard of the change).
      assert has_element?(view, "#cart-summary-shipping", "100")

      cart = reload(cart)
      assert Shop.shipping_quote_status(cart) == :ok
      assert %PickupPoint{id: "P2"} = Shop.cart_shipping_destination(cart).pickup_point
    end

    test "a point listed with a distance shows it, and the cart does not keep it", %{conn: conn} do
      stub!(%{points: fn _locality, _service, _query -> {:ok, far_points()} end})

      {conn, cart, _method} =
        cart_session(conn, destination: %Destination{locality: @springfield})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("point-P1-distance"), "less than 1 km")
      assert has_element?(view, ps("point-P2-distance"), "~7 km")
      refute has_element?(view, ps("point-P3-distance"))
      # A value that says nothing leaves no empty element behind.
      assert has_element?(view, ps("point-P4"))
      refute has_element?(view, ps("point-P4-distance"))

      view |> element(ps("point-P2")) |> render_click()
      settle(view)

      cart = reload(cart)
      stored = cart.metadata["shipping_destination"]["pickup_point"]
      assert stored["id"] == "P2"
      refute Map.has_key?(stored, "distance_m")
      refute Shop.cart_shipping_destination(cart).pickup_point.distance_m
      refute has_element?(view, ps("destination-summary"), "km")
    end

    test "points that cannot take the parcel of the cart are not offered", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L1")) |> render_click()
      settle(view)

      assert_received {:stub_called, :list_pickup_points, [%Locality{id: "L1"}, _service, nil]}
      assert Decimal.equal?(Shop.cart_declared_value(cart), Decimal.new("25"))

      # The cart weighs 500 g; the third point takes 100 g.
      assert has_element?(view, ps("point-P1"))
      refute has_element?(view, ps("point-P3"))
    end

    test "a cart too big for every point found says so, a search that finds nothing says that",
         %{conn: conn} do
      tiny = fn _locality, _service, query ->
        {:ok, points} = points(nil, nil, query)
        {:ok, Enum.filter(points, &(&1.id == "P3"))}
      end

      stub!(%{points: tiny})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L1")) |> render_click()
      settle(view)

      # The carrier lists the 100 g locker; the cart weighs 500 g.
      assert has_element?(
               view,
               ps("points-none-fit"),
               "No point of this method takes this order."
             )

      refute has_element?(view, ps("points-none-found"))

      # A filter that matches no point at all is a search that found nothing.
      view |> form(ps("points-form"), %{"q" => "nowhere"}) |> render_change()
      settle(view)

      assert has_element?(
               view,
               ps("points-none-found"),
               "No delivery points found for this search."
             )

      refute has_element?(view, ps("points-none-fit"))
    end

    test "a chosen point that stops taking the parcel sends the shopper back to the list",
         %{conn: conn} do
      limited = %Destination{
        locality: @springfield,
        pickup_point: %PickupPoint{
          id: "P2",
          number: "2",
          name: "Locker 2",
          kind: :locker,
          limits: %{max_weight_g: 1_200, max_dims_mm: nil, max_declared: nil}
        }
      }

      {conn, cart, _method} = cart_session(conn, destination: limited)
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("destination-summary"), "Locker 2")
      assert has_element?(view, ps("quote-price"), "100")
      refute has_element?(view, ps("point-limits"))

      # Three pieces weigh 1500 g, the locker takes 1200 g.
      [item] = reload(cart).items
      {:ok, _cart} = Shop.update_cart_item(item, 3)
      settle(view)

      assert Shop.shipping_quote_status(reload(cart)) == :needs_destination
      assert has_element?(view, ps("point-limits"))
      refute has_element?(view, ps("destination-rejected"))
      refute has_element?(view, ps("quote-price"))
      assert has_element?(view, ps("editor"))
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("points")} #{ps("point-P1")}")

      view |> element(ps("point-P1")) |> render_click()
      settle(view)

      refute has_element?(view, ps("point-limits"))
      assert has_element?(view, ps("destination-summary"), "Branch 1")
      assert has_element?(view, ps("quote-price"), "100")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
    end

    test "a point without a name is titled by its number", %{conn: conn} do
      numbered = fn _locality, _service, _query ->
        {:ok, [%PickupPoint{id: "N7", number: "7", address: "Main 7"}]}
      end

      stub!(%{points: numbered})

      {conn, _cart, _method} =
        cart_session(conn, destination: %Destination{locality: @springfield})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("point-N7"), "No. 7")
    end

    test "the change button reopens the editor on the same city", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("destination-summary"), "Branch 1")
      refute has_element?(view, ps("editor"))

      view |> element(ps("change")) |> render_click()
      settle(view)

      assert has_element?(view, ps("editor"))
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, ps("point-P2"))

      # Cancelling keeps what the cart has.
      view |> element(ps("cancel-change")) |> render_click()
      assert has_element?(view, ps("destination-summary"), "Branch 1")
    end

    test "a failing city search is an inline message, not a crash", %{conn: conn} do
      stub!(%{localities: {:error, :timeout}})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)

      assert has_element?(view, "#{ps("locality-results")} p.text-error")
      refute has_element?(view, "[id*='-locality-option-']")
      assert has_element?(view, ps("locality-input"))
    end

    test "a rate limited city search says the service is busy", %{conn: conn} do
      stub!(%{localities: {:error, :rate_limited}})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)

      assert has_element?(view, "#{ps("locality-results")} p.text-error", "busy")
      assert has_element?(view, ps("locality-input"))
    end

    test "failing points are an inline message with a retry", %{conn: conn} do
      stub!(%{points: {:error, {:http, 500}}})

      {conn, _cart, _method} =
        cart_session(conn, destination: %Destination{locality: @springfield})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#{ps("points")} p.text-error")
      assert has_element?(view, ps("points-retry"))

      stub!()
      view |> element(ps("points-retry")) |> render_click()
      settle(view)

      assert has_element?(view, ps("point-P1"))
    end
  end

  describe "cart page: typed in" do
    test "a pickup point by its code: checks the format, then quotes", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("manual-form"))
      assert has_element?(view, "#{ps("manual-point")}[pattern='[0-9]{5}']")
      refute has_element?(view, ps("locality-input"))

      view
      |> form(ps("manual-form"), %{"manual" => %{"locality" => "Springfield", "point" => "12"}})
      |> render_submit()

      assert has_element?(view, ps("manual-form"))
      assert has_element?(view, "#{ps("manual-form")} p.text-error")
      refute has_element?(view, ps("quote"))

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "36000"}
      })
      |> render_submit()

      settle(view)

      refute has_element?(view, ps("manual-form"))
      assert has_element?(view, ps("destination-summary"), "Springfield")
      assert has_element?(view, ps("quote-price"), "100")

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %Locality{name: "Springfield", id: nil} = destination.locality
      assert %PickupPoint{id: "36000", extra: %{"manual" => "true"}} = destination.pickup_point
    end

    test "an address after a city search", %{conn: conn} do
      stub!(%{services: [courier(:search)]})
      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/cart")

      refute has_element?(view, ps("address-form"))

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L1")) |> render_click()

      assert has_element?(view, ps("address-form"))
      refute has_element?(view, ps("address-locality"))

      # A street and a house are what an address needs.
      view
      |> form(ps("address-form"), %{"address" => %{"street" => "", "house" => ""}})
      |> render_submit()

      assert has_element?(view, "#{ps("address-form")} p.text-error")

      view
      |> form(ps("address-form"), %{
        "address" => %{
          "street" => "Soborna",
          "house" => "7",
          "apartment" => "12",
          "postcode" => "36000"
        }
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("destination-summary"), "Soborna 7 12")
      assert has_element?(view, ps("quote-price"), "100")

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert destination.locality.id == "L1"

      assert %{street: "Soborna", house: "7", apartment: "12", postcode: "36000"} =
               destination.address
    end

    test "an address typed in whole needs the city and the postcode", %{conn: conn} do
      stub!(%{services: [courier(:manual, postcode_required: true)]})
      {conn, _cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("address-locality"))
      assert has_element?(view, ps("address-postcode") <> "[required]")
      refute has_element?(view, ps("locality-input"))

      view
      |> form(ps("address-form"), %{
        "address" => %{"street" => "Soborna", "house" => "7", "locality" => "", "postcode" => ""}
      })
      |> render_submit()

      assert has_element?(view, "#{ps("address-form")} p.text-error")
      refute has_element?(view, ps("quote"))

      view
      |> form(ps("address-form"), %{
        "address" => %{
          "street" => "Soborna",
          "house" => "7",
          "locality" => "Springfield",
          "postcode" => "36000"
        }
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("destination-summary"), "Springfield")
      assert has_element?(view, ps("quote-price"), "100")
    end

    test "an address typed in whole does not need a postcode the carrier does not ask for",
         %{conn: conn} do
      stub!(%{services: [courier(:manual)]})
      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("address-postcode"))
      refute has_element?(view, ps("address-postcode") <> "[required]")

      # The city is still required.
      view
      |> form(ps("address-form"), %{
        "address" => %{"street" => "Main", "house" => "7", "locality" => "", "postcode" => ""}
      })
      |> render_submit()

      assert has_element?(view, "#{ps("address-form")} p.text-error")

      view
      |> form(ps("address-form"), %{
        "address" => %{
          "street" => "Main",
          "house" => "7",
          "locality" => "Springfield",
          "postcode" => ""
        }
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("destination-summary"), "Springfield")
      assert has_element?(view, ps("quote-price"), "100")

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert destination.address.postcode == nil
      assert destination.locality.name == "Springfield"
    end

    test "a point the carrier refuses sends the shopper back to the editor", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [
        StubProvider,
        RejectingProvider
      ])

      {conn, cart, _method} = cart_session(conn, provider: "rejecting")
      {:ok, view, _html} = live(conn, "/cart")

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "00000"}
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("destination-rejected"))
      assert has_element?(view, ps("manual-form"))
      refute has_element?(view, ps("quote-price"))
      assert Shop.shipping_quote_status(reload(cart)) == :needs_destination

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "36000"}
      })
      |> render_submit()

      settle(view)

      refute has_element?(view, ps("destination-rejected"))
      assert has_element?(view, ps("quote-price"), "20")
    end

    test "a service that asks for nothing is quoted straight away", %{conn: conn} do
      stub!(%{services: [%Service{key: "plain", label: "Plain", destination: :none}]})
      {conn, cart, _method} = cart_session(conn, service: "plain")
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      refute has_element?(view, ps("editor"))
      refute has_element?(view, ps("destination-summary"))
      assert has_element?(view, ps("quote-price"), "100")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
    end
  end

  describe "the quote" do
    test "an answer that cannot be had falls back to the price of the method, flagged",
         %{conn: conn} do
      stub!(%{quote: {:error, :timeout}})
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("quote-fallback"))
      assert has_element?(view, ps("quote-price"), "7.00")
      refute has_element?(view, ps("quote-unavailable"))
      assert Shop.shipping_quote_status(reload(cart)) == :fallback
    end

    test "a carrier that refuses the cart makes the method unavailable, with the reason",
         %{conn: conn} do
      stub!(%{quote: {:error, :too_heavy}})
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("quote-unavailable"))
      refute has_element?(view, ps("quote-price"))
      assert Shop.shipping_quote_status(reload(cart)) == :unavailable
    end

    test "a provider that is no longer configured is not available for this order",
         %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [])

      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, "#{ps("service-error")} #{ps("quote-unavailable")}")
      refute has_element?(view, ps("editor"))
    end

    test "a pay-on-delivery method shows the estimate the buyer pays the carrier",
         %{conn: conn} do
      {conn, _cart, _method} =
        cart_session(conn, destination: branch("P1"), pay_on_delivery: true)

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("quote-price"), "100")
      assert has_element?(view, ps("quote-price"), "carrier")
      assert has_element?(view, ps("quote-cod-fee"), "20")
    end

    test "a quote that is out of date is asked for again, once", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert_received {:stub_called, :quote, _}
      refute_received {:stub_called, :quote, _}

      # A bigger order is a different request: the old quote is stale.
      [item] = reload(cart).items
      {:ok, _cart} = Shop.update_cart_item(item, 3)
      _ = render(view)
      settle(view)

      assert_received {:stub_called, :quote, [request]}
      assert Decimal.equal?(request.declared_value, Decimal.new("75"))
      assert has_element?(view, ps("quote-price"), "100")
      assert Shop.shipping_quote_status(reload(cart)) == :ok

      # And not a third time.
      _ = render(view)
      refute_received {:stub_called, :quote, _}
    end

    test "a carrier whose quotes are expired on arrival is not called in a loop",
         %{conn: conn} do
      expired = fn _request, ctx ->
        {:ok,
         %Quote{
           amount: Decimal.new(100),
           currency: ctx.currency,
           expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
         }}
      end

      stub!(%{quote: expired})
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")

      for _round <- 1..5 do
        settle(view)
        _ = render(view)
      end

      assert Shop.shipping_quote_status(reload(cart)) == :stale
      assert has_element?(view, ps("quote-retry"))
      assert quote_calls() <= 3
    end

    test "the cart's status can always be renewed by hand", %{conn: conn} do
      stub!(%{quote: {:error, :timeout}})
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("quote-fallback"))
      flush_quote_calls()

      stub!()
      view |> element(ps("quote-retry")) |> render_click()
      settle(view)

      assert quote_calls() == 1
      refute has_element?(view, ps("quote-fallback"))
      assert has_element?(view, ps("quote-price"), "100")
    end
  end

  describe "the country of the cart" do
    test "the city and point lookups are made for it", %{conn: conn} do
      me = self()

      stub!(%{
        localities: fn _query, ctx ->
          send(me, {:searched, ctx.country})
          {:ok, [@springfield]}
        end,
        points: fn locality, service, query, ctx ->
          send(me, {:listed, ctx.country})
          points(locality, service, query)
        end
      })

      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Spr"}) |> render_change()
      settle(view)
      assert_received {:searched, "US"}

      view |> element(ps("locality-option-L1")) |> render_click()
      settle(view)
      assert_received {:listed, "US"}
    end
  end

  describe "the carrier is not for a client to spam" do
    test "searches are coalesced: one in flight, the latest text wins", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 200)
      stub!(%{localities: gated_localities(self())})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      search = fn text ->
        view |> form(ps("locality-form"), %{"q" => text}) |> render_change()
      end

      search.("Po")
      assert_receive {:locality_search, worker, "Po"}

      # While that one is out, more is typed: nothing else is asked yet.
      search.("Pol")
      search.("Polt")
      search.("Polta")
      refute_receive {:locality_search, _worker, _query}, 50

      send(worker, :answer)

      # What followed is asked once, for the last text.
      assert_receive {:locality_search, worker, "Polta"}, 1000
      send(worker, :answer)
      refute_receive {:locality_search, _worker, _query}, 300

      settle(view)
      assert has_element?(view, ps("locality-option-L1"))
    end

    test "a short text asks nothing and drops what was asked", %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      assert_receive {:locality_search, worker, "Pol"}

      view |> form(ps("locality-form"), %{"q" => "P"}) |> render_change()
      send(worker, :answer)
      settle(view)

      refute has_element?(view, "[id*='-locality-option-']")
      refute_receive {:locality_search, _worker, _query}, 100
    end

    test "a late answer to an earlier search does not undo the city that was picked",
         %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      assert_receive {:locality_search, first, "Pol"}
      send(first, :answer)
      settle(view)

      # A second search is on its way when the city is picked from the first.
      view |> form(ps("locality-form"), %{"q" => "Polt"}) |> render_change()
      assert_receive {:locality_search, second, "Polt"}
      view |> element(ps("locality-option-L1")) |> render_click()
      send(second, :answer)
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      refute has_element?(view, "[id*='-locality-option-']")
      refute has_element?(view, ps("locality-input"))
      assert Shop.cart_shipping_destination(reload(cart)).locality.id == "L1"
    end

    test "the filter is throttled the same way", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 200)

      {conn, _cart, _method} =
        cart_session(conn, destination: %Destination{locality: @springfield})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)
      flush_calls(:list_pickup_points)

      for text <- ["l", "lo", "loc", "lock"] do
        view |> form(ps("points-form"), %{"q" => text}) |> render_change()
      end

      assert_receive {:stub_called, :list_pickup_points, [_locality, _service, "lock"]}, 1000
      settle(view)
      assert count_calls(:list_pickup_points) <= 2
    end

    test "the quote is not asked by hand while it is asked, nor when it is settled" do
      handle = fn quote_state, status ->
        socket =
          socket_with(%{
            quote_state: quote_state,
            snapshot: %{status: status},
            cart: %Cart{},
            locale: "en",
            auto_key: nil
          })

        {:noreply, socket} = ShippingDestinationPicker.handle_event("requote", %{}, socket)
        socket.assigns.quote_state
      end

      # Asked for: a stale or estimated price, nothing in flight.
      assert handle.(:idle, :stale) == :loading
      assert handle.(:idle, :missing) == :loading
      assert handle.(:idle, :fallback) == :loading
      assert handle.(:error, :stale) == :loading

      # Not asked for: in flight, or settled.
      assert handle.(:loading, :stale) == :loading
      assert handle.(:idle, :ok) == :idle
      assert handle.(:idle, :unavailable) == :idle
      assert handle.(:idle, :needs_destination) == :idle
    end

    test "a filter without a city asks nothing" do
      lookups = %{
        localities: %{at: nil, pending: false, timer: false},
        points: %{at: nil, pending: false, timer: false}
      }

      for event <- ["filter_points", "retry_points"],
          assigns <- [
            %{editing: true, locality: nil},
            %{editing: false, locality: %Locality{id: "L1", name: "Springfield"}}
          ] do
        socket =
          socket_with(
            Map.merge(assigns, %{lookups: lookups, points_state: :idle, point_query: ""})
          )

        {:noreply, socket} =
          ShippingDestinationPicker.handle_event(event, %{"q" => "any"}, socket)

        assert socket.assigns.lookups.points.at == nil
        assert socket.assigns.points_state == :idle
      end
    end

    test "events that store a destination need a service that takes it", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, _view, _html} = live(conn, "/cart")

      # A transient service failure leaves no service at all.
      for service <- [nil, %Service{key: "courier", destination: :address, lookup: :manual}] do
        socket = socket_with(%{service: service, locality: nil, points: []})

        assert {:noreply, %Phoenix.LiveView.Socket{}} =
                 ShippingDestinationPicker.handle_event(
                   "apply_manual",
                   %{"manual" => %{"locality" => "Springfield", "point" => "12345"}},
                   socket
                 )
      end

      socket = socket_with(%{service: nil, locality: nil, points: []})

      assert {:noreply, %Phoenix.LiveView.Socket{}} =
               ShippingDestinationPicker.handle_event(
                 "apply_address",
                 %{"address" => %{"street" => "Main", "house" => "7"}},
                 socket
               )

      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "a client repeating a destination faster than the lookups may run is not answered",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 60_000)
      stub!(%{services: [courier(:manual)]})
      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/cart")

      submit = fn street ->
        view
        |> form(ps("address-form"), %{
          "address" => %{"street" => street, "house" => "7", "locality" => "Springfield"}
        })
        |> render_submit()
      end

      submit.("First")
      settle(view)

      assert %{street: "First"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:address)

      # The editor is open again (the shopper changed their mind), and the
      # second submit comes too soon.
      view |> element(ps("change")) |> render_click()
      submit.("Second")
      settle(view)

      assert %{street: "First"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:address)
    end

    test "events of a shape nobody sends are ignored", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      # Form encoding turns 42 into the valid search string "42". Push JSON
      # so these remain malformed values rather than starting a real lookup.
      for q <- [%{"a" => ["b"]}, 42, nil] do
        view
        |> with_target("##{Process.get(:picker_id)}")
        |> render_hook("locality_search", %{"q" => q})
      end

      assert has_element?(view, ps("locality-input"))
      assert Shop.cart_shipping_destination(reload(cart)) == nil
      refute_received {:stub_called, :search_localities, _}

      # The rest of it never comes from a browser: the handlers take it in stride.
      socket =
        socket_with(%{
          service: %Service{key: "branch", destination: :pickup_point, lookup: :manual},
          localities: [],
          points: [],
          lookups: %{
            localities: %{at: nil, pending: false, timer: false},
            points: %{at: nil, pending: false, timer: false}
          }
        })

      for {event, params} <- [
            {"locality_search", %{"q" => %{"x" => 1}}},
            {"locality_search", %{}},
            {"pick_locality", %{"id" => %{"x" => 1}}},
            {"pick_point", %{}},
            {"manual_change", %{"manual" => "oops"}},
            {"apply_manual", %{"manual" => [1]}},
            {"address_change", %{"address" => 5}},
            {"apply_address", %{"address" => [1, 2]}},
            {"no_such_event", %{"a" => 1}}
          ] do
        assert {:noreply, %Phoenix.LiveView.Socket{}} =
                 ShippingDestinationPicker.handle_event(event, params, socket)
      end
    end
  end

  describe "what a client types is capped" do
    test "the inputs say so", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")
      assert has_element?(view, ps("locality-input") <> "[maxlength='64']")

      stub!(%{services: [manual_branch()]})
      {conn, _cart, _method} = cart_session(build_conn())
      {:ok, view, _html} = live(conn, "/cart")
      assert has_element?(view, ps("manual-point") <> "[maxlength='64']")
      assert has_element?(view, ps("manual-locality") <> "[maxlength='255']")

      stub!(%{services: [courier(:manual)]})
      {conn, _cart, _method} = cart_session(build_conn(), service: "courier")
      {:ok, view, _html} = live(conn, "/cart")

      for field <- ~w(locality street house apartment postcode) do
        assert has_element?(view, ps("address-#{field}") <> "[maxlength='255']")
      end
    end

    test "a long search text reaches the carrier cut", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => String.duplicate("x", 500)}) |> render_change()
      settle(view)

      assert_received {:stub_called, :search_localities, [query]}
      assert String.length(query) == 64
    end

    test "a code over the cap is refused, not cut and not matched", %{conn: conn} do
      # No format to match: only the length stands between the code and the cart.
      stub!(%{
        services: [%Service{key: "branch", destination: :pickup_point, lookup: :manual}]
      })

      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => String.duplicate("9", 5000)}
      })
      |> render_submit()

      assert has_element?(view, ps("manual-form") <> " p.text-error")
      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "the fields of a form are only its own, each cut", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view
      |> element(ps("manual-form"))
      |> render_change(%{
        "manual" => %{"locality" => String.duplicate("a", 600), "point" => "123", "evil" => "x"}
      })

      assert has_element?(
               view,
               ps("manual-locality") <> "[value='#{String.duplicate("a", 255)}']"
             )

      assert has_element?(view, ps("manual-point") <> "[value='123']")
      refute render(view) =~ "evil"
    end
  end

  describe "typed values and the page around the picker" do
    test "survive the page rendering again", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view
      |> form(ps("manual-form"), %{"manual" => %{"locality" => "Pol", "point" => "123"}})
      |> render_change()

      # The cart changes elsewhere: the page renders again, the picker updates.
      [item] = reload(cart).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      settle(view)

      assert has_element?(view, ps("manual-locality") <> "[value='Pol']")
      assert has_element?(view, ps("manual-point") <> "[value='123']")
    end

    test "a locality search keeps its text when the page renders again", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      settle(view)

      [item] = reload(cart).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      settle(view)

      assert has_element?(view, ps("locality-input") <> "[value='Pol']")
      assert has_element?(view, ps("locality-option-L1"))
    end

    test "changing the method while the lookups are out does not trouble the page",
         %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, cart, first} = cart_session(conn)
      second = method!([])
      {:ok, view, _html} = live(conn, "/cart")

      view |> form(ps("locality-form"), %{"q" => "Pol"}) |> render_change()
      assert_receive {:locality_search, worker, "Pol"}

      view
      |> element("#cart-shipping-methods input[phx-value-method_uuid='#{second.uuid}']")
      |> render_click()

      send(worker, :answer)
      settle(view)

      assert reload(cart).shipping_method_uuid == second.uuid
      assert has_element?(view, "#shipping-picker-#{second.uuid}")
      refute has_element?(view, "#shipping-picker-#{first.uuid}")
      refute has_element?(view, "[id*='-locality-option-']")
    end
  end

  describe "services that cannot be listed" do
    test "a failure that may pass is a retry, not a refusal", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      stub!(%{modes: %{services: :crash}})
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("service-error"))
      assert has_element?(view, ps("service-retry"))
      refute has_element?(view, ps("quote-unavailable"))

      # The carrier is back: the retry brings the picker back too.
      stub!()
      view |> element(ps("service-retry")) |> render_click()
      settle(view)

      refute has_element?(view, ps("service-error"))
      assert has_element?(view, ps("destination-summary"), "Branch 1")
      assert Shop.shipping_quote_status(reload(cart)) in [:ok, :stale, :missing]
    end

    test "a refusal that carries details is shown, not a crash", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      stub!(%{services: {:error, {:service_unavailable, "closed for the season"}}})

      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("quote-unavailable"))
      refute has_element?(view, ps("service-retry"))
    end

    test "the review stays on the review and offers the retry", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")
      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")

      # The quote ages out while the carrier cannot list its services.
      stub!(%{modes: %{services: :crash}})
      age_quote!(cart, 31)
      send(view.pid, {:shipping_selected, reload(cart)})
      settle(view)

      refute has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, "#checkout-review-shipping-blocked")
      assert has_element?(view, "#checkout-review-retry-shipping")
      assert has_element?(view, "#checkout-confirm-order[disabled]")

      stub!()
      view |> element("#checkout-review-retry-shipping") |> render_click()
      settle(view)

      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
    end
  end

  describe "the total while the delivery is not settled" do
    test "the cart page says it is an estimate", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      stub!(%{quote: gated_quote(self())})
      {:ok, view, _html} = live(conn, "/cart")

      assert_receive {:quote_waiting, worker}
      assert has_element?(view, "#cart-summary-shipping", "To be calculated")
      assert has_element?(view, "#cart-summary-total-estimate")

      send(worker, :answer)
      settle(view)

      refute has_element?(view, "#cart-summary-total-estimate")
      assert has_element?(view, "#cart-summary-shipping", "100")
    end

    test "a method the carrier refuses reads not available", %{conn: conn} do
      stub!(%{quote: {:error, :too_heavy}})
      {conn, _cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-summary-shipping", "Not available")
      refute has_element?(view, "#cart-summary-total-estimate")
    end

    test "a free method that fell back to its price does not claim an estimate",
         %{conn: conn} do
      stub!(%{quote: {:error, :timeout}})
      {conn, cart, method} = cart_session(conn, destination: branch("P1"))

      {:ok, _method} =
        Shop.update_shipping_method(method, %{"free_above_amount" => "10"})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert Shop.shipping_quote_status(reload(cart)) == :fallback
      assert has_element?(view, ps("quote-price"), "FREE")
      refute has_element?(view, ps("quote-fallback"))
    end
  end

  # -- the checkout -----------------------------------------------------

  describe "checkout" do
    test "the shipping step has the picker; continue waits for a settled price",
         %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, _cart, method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step(view)

      assert has_element?(view, "#checkout-shipping-step #shipping-picker-#{method.uuid}")
      assert has_element?(view, "#checkout-shipping-continue[disabled]")
      assert has_element?(view, "#checkout-summary-shipping", "To be calculated")

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "36000"}
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("quote-price"), "100")
      refute has_element?(view, "#checkout-shipping-continue[disabled]")
      assert has_element?(view, "#checkout-summary-shipping", "100")

      view |> element("#checkout-shipping-continue") |> render_click()

      # The review shows where it goes, when, and the carrier's fee.
      assert has_element?(view, "#checkout-review-shipping-destination", "Springfield")
      assert has_element?(view, "#checkout-review-shipping-eta")
      assert has_element?(view, "#checkout-review-shipping-cod-fee", "20")
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      refute has_element?(view, "#checkout-review-shipping-blocked")
    end

    test "a method the carrier cannot serve keeps the shopper on the step", %{conn: conn} do
      stub!(%{services: [manual_branch()], quote: {:error, :too_heavy}})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step(view)

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "36000"}
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("quote-unavailable"))
      assert has_element?(view, "#checkout-shipping-continue[disabled]")
      assert has_element?(view, "#checkout-summary-shipping", "Not available")
      refute has_element?(view, "#checkout-summary-total-estimate")

      # Even a click that was not offered moves nothing.
      render_click(view, "shipping_continue", %{})
      assert has_element?(view, "#checkout-shipping-step")
      refute has_element?(view, "#checkout-confirm-order")
      assert Shop.shipping_quote_status(reload(cart)) == :unavailable
    end

    test "a method picked on the cart page without a place is finished at checkout",
         %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, _cart, method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # Not the review: the cart has no place to deliver to.
      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, "#shipping-picker-#{method.uuid}")
      refute has_element?(view, "#checkout-confirm-order")
    end

    test "the order is placed at the quoted price and the confirmation shows where it goes",
         %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step(view)

      view
      |> form(ps("manual-form"), %{
        "manual" => %{"locality" => "Springfield", "point" => "36000"}
      })
      |> render_submit()

      settle(view)
      view |> element("#checkout-shipping-continue") |> render_click()
      view |> element("#checkout-confirm-order") |> render_click()

      {path, _flash} = assert_redirect(view)
      assert path =~ "/checkout/complete/"

      order_uuid = path |> String.split("/") |> List.last()
      {:ok, complete, _html} = live(conn, "/checkout/complete/#{order_uuid}")

      assert has_element?(complete, "#order-shipping-destination", "Springfield")
      assert has_element?(complete, "#order-shipping-eta")
      assert has_element?(complete, "#order-shipping-cod-fee", "20")
      refute has_element?(complete, "#order-shipping-fallback")

      order = Billing.get_order_by_uuid(order_uuid)
      assert order.metadata["shipping_provider"] == %{"provider" => "stub", "service" => "branch"}
      assert reload(cart).status == "converted"
    end

    test "a price that went stale on the review is renewed without a click", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # The cart is settled: straight to the review.
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      stub!(%{quote: gated_quote(self())})

      # Time passes: the carrier's answer ages out.
      age_quote!(cart, 31)
      send(view.pid, {:shipping_selected, reload(cart)})
      _ = :sys.get_state(view.pid)

      # The carrier is asked, and nothing can be confirmed until it answers.
      assert_receive {:quote_waiting, worker}
      assert has_element?(view, "#checkout-review-shipping-requoting")
      assert has_element?(view, "#checkout-confirm-order[disabled]")

      send(worker, :answer)
      settle(view)

      assert quote_calls() == 1
      refute has_element?(view, "#checkout-review-shipping-requoting")
      refute has_element?(view, "#checkout-review-shipping-blocked")
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
    end

    test "a new payment option renews the price, which depends on cash on delivery",
         %{conn: conn} do
      FakeProviders.use_fake_for_test()
      stripe = ensure_payment_option("stripe", requires_billing_profile: false)
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      flush_quote_calls()

      # Back to the payment step, an option that is not cash on delivery.
      view |> element("button[phx-click='back_to_payment']") |> render_click()
      view |> element("input[phx-value-option_uuid='#{stripe.uuid}']") |> render_click()
      view |> element("button[phx-click='proceed_to_billing']") |> render_click()

      assert Shop.shipping_quote_status(reload(cart)) == :stale

      stub!(%{quote: gated_quote(self())})
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # Not the shipping step: the place is known, only the price is renewed.
      refute has_element?(view, "#checkout-shipping-step")
      assert_receive {:quote_waiting, worker}
      assert has_element?(view, "#checkout-review-shipping-requoting")
      assert has_element?(view, "#checkout-confirm-order[disabled]")

      send(worker, :answer)
      settle(view)

      assert_received {:stub_called, :quote, [request]}
      assert request.cod_amount == nil
      assert Shop.shipping_quote_status(reload(cart)) == :ok
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
    end

    test "confirming a price that went stale renews it first and orders nothing",
         %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      stub!(%{quote: gated_quote(self())})

      # The page does not know yet: the click arrives for a stale cart.
      age_quote!(cart, 31)
      render_click(view, "confirm_order", %{})

      assert_receive {:quote_waiting, worker}
      assert has_element?(view, "#checkout-confirm-order[disabled]")
      assert reload(cart).status == "active"

      send(worker, :answer)
      settle(view)

      assert reload(cart).status == "active"
      assert Shop.shipping_quote_status(reload(cart)) == :ok
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")

      # The next click places the order.
      view |> element("#checkout-confirm-order") |> render_click()
      {path, _flash} = assert_redirect(view)
      assert path =~ "/checkout/complete/"
    end

    test "a carrier whose quotes are expired on arrival is asked at most three times",
         %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")
      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")

      expired = fn _request, ctx ->
        {:ok,
         %Quote{
           amount: Decimal.new(100),
           currency: ctx.currency,
           expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
         }}
      end

      stub!(%{quote: expired})
      age_quote!(cart, 31)
      send(view.pid, {:shipping_selected, reload(cart)})

      for _round <- 1..6 do
        settle(view)
        send(view.pid, {:shipping_selected, reload(cart)})
      end

      settle(view)

      assert quote_calls() <= 3
      assert has_element?(view, "#checkout-review-shipping-blocked")
      assert has_element?(view, "#checkout-confirm-order[disabled]")
      refute has_element?(view, "#checkout-review-shipping-requoting")
    end

    test "an estimated price that aged out is renewed on the review as well", %{conn: conn} do
      stub!(%{quote: {:error, :timeout}})
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      assert Shop.shipping_quote_status(reload(cart)) == :fallback

      {:ok, view, _html} = live(conn, "/checkout")
      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # An estimate does not stop the order...
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
      assert has_element?(view, "#checkout-review-shipping-fallback")

      # ...until two minutes pass: then the carrier is asked again.
      stub!()
      age_quote!(cart, 3)
      send(view.pid, {:shipping_selected, reload(cart)})
      settle(view)

      assert quote_calls() == 1
      assert Shop.shipping_quote_status(reload(cart)) == :ok
      refute has_element?(view, "#checkout-review-shipping-fallback")
      assert has_element?(view, "#checkout-confirm-order:not([disabled])")
    end

    test "a place the carrier turns down sends the review back to the shipping step",
         %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"), quoted: true)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # The method can no longer serve this cart (the carrier's word).
      stub!(%{quote: {:error, :too_heavy}})
      age_quote!(cart, 31)
      send(view.pid, {:shipping_selected, reload(cart)})
      settle(view)

      assert Shop.shipping_quote_status(reload(cart)) == :unavailable
      assert has_element?(view, "#checkout-confirm-order[disabled]")
      assert has_element?(view, "#checkout-review-shipping-blocked")

      view |> element("#checkout-review-recheck-shipping") |> render_click()

      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, ps("quote-unavailable"))
      assert has_element?(view, "#checkout-shipping-continue[disabled]")
    end
  end

  # -- the order pages --------------------------------------------------

  describe "order confirmation" do
    test "shows where the parcel goes, the delivery time and the carrier's fee", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, cart} = Shop.quote_cart_shipping(cart)

      {:ok, order} =
        Shop.convert_cart_to_order(cart, billing_data: complete_billing("US", "picker-complete"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-line-shipping #order-shipping-destination", "Springfield")
      assert has_element?(view, "#order-line-shipping #order-shipping-destination", "Branch 1")
      assert has_element?(view, "#order-shipping-eta")
      assert has_element?(view, "#order-shipping-cod-fee", "20")
    end

    test "an estimated price is marked as such", %{conn: conn} do
      stub!(%{quote: {:error, :timeout}})
      {conn, cart, _method} = cart_session(conn, destination: branch("P1"))
      {:ok, cart} = Shop.quote_cart_shipping(cart)

      {:ok, order} =
        Shop.convert_cart_to_order(cart, billing_data: complete_billing("US", "picker-fallback"))

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-shipping-fallback")
    end

    test "an ordinary method's line carries no carrier details", %{conn: conn} do
      session_id = "picker-plain-#{System.unique_integer([:positive])}"

      {:ok, method} =
        Shop.create_shipping_method(%{
          "name" => "Plain #{System.unique_integer([:positive])}",
          "price" => "5.00",
          "active" => true
        })

      {:ok, cart} = Shop.create_cart(session_id: session_id)
      {:ok, cart} = Shop.add_to_cart(cart, physical_product!(), 1)
      {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")

      {:ok, order} =
        Shop.convert_cart_to_order(cart, billing_data: complete_billing("US", "picker-plain"))

      conn =
        Plug.Test.init_test_session(conn, %{
          "shop_session_id" => session_id,
          "shop_session_trusted" => true
        })

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-line-shipping")
      refute has_element?(view, "#order-shipping-details")
    end
  end

  describe "choosing the service" do
    test "a method with one service offers no choice", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("editor"))
      refute has_element?(view, ps("service-choice"))
    end

    test "the cart page offers the services; the choice changes what is asked", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, ps("service-choice"))
      assert has_element?(view, "#{ps("service-branch")}[checked]")
      assert has_element?(view, ps("service-courier"))
      refute has_element?(view, "#{ps("service-courier")}[checked]")
      assert has_element?(view, ps("locality-input"))
      refute has_element?(view, ps("address-form"))

      view |> element(ps("service-courier")) |> render_click()
      settle(view)

      assert has_element?(view, "#{ps("service-courier")}[checked]")
      refute has_element?(view, "#{ps("service-branch")}[checked]")
      assert has_element?(view, ps("address-form"))
      refute has_element?(view, ps("locality-input"))
      assert reload(cart).metadata["shipping_service"] == "courier"
    end

    test "the price is asked for the service chosen", %{conn: conn} do
      stub!(%{
        notify: nil,
        quote: fn request, ctx ->
          amount = if request.service == "courier", do: "250", else: "100"
          {:ok, %Quote{amount: Decimal.new(amount), currency: ctx.currency, source: :api}}
        end
      })

      {conn, cart, _method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, view, _html} = live(conn, "/cart")

      view |> element(ps("service-courier")) |> render_click()
      settle(view)

      view
      |> form(ps("address-form"), %{
        "address" => %{"locality" => "Springfield", "street" => "Main", "house" => "1"}
      })
      |> render_submit()

      settle(view)

      assert has_element?(view, ps("quote-price"), "250")
      assert has_element?(view, "#cart-summary-shipping", "250")
      assert Shop.cart_shipping_service_key(reload(cart)) == "courier"
    end

    test "the checkout shipping step offers it too", %{conn: conn} do
      {conn, _cart, method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step(view)

      assert has_element?(view, "#checkout-shipping-step #shipping-picker-#{method.uuid}")
      assert has_element?(view, ps("service-choice"))

      view |> element(ps("service-courier")) |> render_click()
      settle(view)

      assert has_element?(view, "#{ps("service-courier")}[checked]")
      assert has_element?(view, ps("address-form"))
    end

    test "the city and point lookups are for the service chosen", %{conn: conn} do
      test_pid = self()

      services = [
        %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
        %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search}
      ]

      stub!(%{
        services: services,
        localities: fn _query, ctx ->
          send(test_pid, {:searched_for, ctx.service})
          {:ok, [@springfield]}
        end
      })

      {conn, _cart, _method} = cart_session(conn, services: ["branch", "locker"])
      {:ok, view, _html} = live(conn, "/cart")

      view |> element(ps("service-locker")) |> render_click()
      settle(view)

      view |> form(ps("locality-form"), %{"q" => "Spr"}) |> render_change()
      settle(view)
      assert_received {:searched_for, "locker"}

      view |> element(ps("locality-option-L1")) |> render_click()
      settle(view)

      assert_received {:stub_called, :list_pickup_points, [%Locality{id: "L1"}, "locker", nil]}
    end

    test "a destination for an implicit default is picked again after that service is removed",
         %{conn: conn} do
      stub!(%{
        services: [
          %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
          %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search}
        ]
      })

      {conn, cart, method} =
        cart_session(conn, services: ["branch", "locker"], destination: branch("P1"))

      block = Map.put(method.metadata["shipping_provider"], "services", ["locker"])
      metadata = Map.put(method.metadata, "shipping_provider", block)
      {:ok, _method} = Shop.update_shipping_method(method, %{metadata: metadata})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, ps("editor"))
      refute has_element?(view, ps("quote-price"))
      assert Shop.shipping_quote_status(reload(cart)) == :needs_destination

      view |> element(ps("point-P2")) |> render_click()
      settle(view)

      assert has_element?(view, ps("destination-summary"), "Locker 2")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
      assert reload(cart).metadata["shipping_service"] == "locker"
    end

    test "a cart whose chosen service the admin removed can pick a new place", %{conn: conn} do
      stub!(%{
        services: [
          %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
          %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search}
        ]
      })

      {conn, cart, method} = cart_session(conn, services: ["branch", "locker"])
      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")

      {:ok, cart} =
        Shop.set_cart_shipping_destination(cart, %Destination{
          locality: @springfield,
          pickup_point: %PickupPoint{id: "P9", name: "Locker 9"}
        })

      block = Map.put(method.metadata["shipping_provider"], "services", ["branch"])
      metadata = Map.put(method.metadata, "shipping_provider", block)
      {:ok, _method} = Shop.update_shipping_method(method, %{metadata: metadata})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      # One service is left: nothing to choose, and the old place is refused.
      refute has_element?(view, ps("service-choice"))
      assert has_element?(view, ps("editor"))
      refute has_element?(view, ps("quote-price"))

      view |> element(ps("point-P1")) |> render_click()
      settle(view)

      assert has_element?(view, ps("destination-summary"), "Branch 1")
      assert has_element?(view, ps("quote-price"), "100")
      assert reload(cart).metadata["shipping_service"] == "branch"
    end

    test "a stale cart with several services left clears the choice by clicking the one shown",
         %{conn: conn} do
      stub!(%{
        services: [
          %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
          %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search},
          %Service{key: "courier", label: "Courier", destination: :address, lookup: :manual}
        ]
      })

      {conn, cart, method} = cart_session(conn, services: ["branch", "locker", "courier"])
      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")

      {:ok, cart} =
        Shop.set_cart_shipping_destination(cart, %Destination{
          locality: @springfield,
          pickup_point: %PickupPoint{id: "P9", name: "Locker 9"}
        })

      block = Map.put(method.metadata["shipping_provider"], "services", ["branch", "courier"])
      metadata = Map.put(method.metadata, "shipping_provider", block)
      {:ok, _method} = Shop.update_shipping_method(method, %{metadata: metadata})

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      # The default service is shown selected, the old place is refused.
      assert has_element?(view, "#{ps("service-branch")}[checked]")
      assert has_element?(view, ps("editor"))
      assert reload(cart).metadata["shipping_service"] == "locker"

      view |> element(ps("service-branch")) |> render_click()
      settle(view)

      assert reload(cart).metadata["shipping_service"] == "branch"

      view |> element(ps("point-P1")) |> render_click()
      settle(view)

      assert has_element?(view, ps("quote-price"), "100")
      assert Shop.shipping_quote_status(reload(cart)) == :ok
    end

    test "an event for a service that is not on offer stores nothing", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, _view, _html} = live(conn, "/cart")

      branch = %Service{key: "branch", destination: :pickup_point, lookup: :search}
      courier = %Service{key: "courier", destination: :address, lookup: :manual}

      socket =
        socket_with(%{
          cart: reload(cart),
          snapshot: %{service: branch, choices: [branch, courier]}
        })

      for service <- ["teleport", "", 5] do
        assert {:noreply, %Phoenix.LiveView.Socket{}} =
                 ShippingDestinationPicker.handle_event(
                   "choose_service",
                   %{"service" => service},
                   socket
                 )

        assert reload(cart).metadata["shipping_service"] == nil
      end

      # The same event for a service on offer is taken.
      assert {:noreply, %Phoenix.LiveView.Socket{}} =
               ShippingDestinationPicker.handle_event(
                 "choose_service",
                 %{"service" => "courier"},
                 socket
               )

      assert reload(cart).metadata["shipping_service"] == "courier"
    end
  end

  describe "checkout: the billing address offered as the delivery place" do
    test "the only city of that name is chosen and its points are listed", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "springfield"})
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      refute has_element?(view, ps("locality-input"))
      assert has_element?(view, "#{ps("points")} #{ps("point-P1")}")
      assert has_element?(view, ps("suggestion-hint"))
      assert_received {:stub_called, :search_localities, ["springfield"]}

      # The city is on the cart, as when it is picked from the list: no point.
      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %Locality{id: "L1"} = destination.locality
      assert destination.pickup_point == nil
    end

    test "the carrier's spelling with diacritics is the same city", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [%Locality{id: "R1", name: "Rīga"}]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Riga"})
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Rīga")

      assert %Locality{id: "R1"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "several cities of that name: the list is shown, with the city in the search box",
         %{conn: conn} do
      other = %Locality{id: "L3", name: "Springfield", region: "Other region"}
      stub!(%{localities: fn _query -> {:ok, [@springfield, other]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")
      assert has_element?(view, ps("locality-option-L1"))
      assert has_element?(view, ps("locality-option-L3"))
      refute has_element?(view, ps("locality-selected"))
      assert has_element?(view, ps("suggestion-hint"))
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "a second city of that name beyond the cut of the list: still no choice", %{conn: conn} do
      fillers = for n <- 1..14, do: %Locality{id: "F#{n}", name: "Springfield Fill #{n}"}
      other = %Locality{id: "L9", name: "Springfield", region: "Other region"}
      stub!(%{localities: fn _query -> {:ok, [@springfield] ++ fillers ++ [other]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, ps("locality-option-L1"))
      refute has_element?(view, ps("locality-option-L9"))
      refute has_element?(view, ps("locality-selected"))
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "only a longer name found: the list is shown and nothing is chosen", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Spring"})
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Spring']")
      assert has_element?(view, ps("locality-option-L1"))
      refute has_element?(view, ps("locality-selected"))
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "nothing found: the empty state, with the city in the search box to edit", %{conn: conn} do
      stub!(%{
        localities: fn
          "Kyiv" -> {:ok, [@kyiv]}
          _query -> {:ok, []}
        end
      })

      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")
      assert has_element?(view, ps("locality-results"), "Nothing found")
      refute has_element?(view, ps("locality-selected"))

      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L2")) |> render_click()

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      refute has_element?(view, ps("suggestion-hint"))
    end

    test "an address service typed in: the form is filled in and nothing is saved",
         %{conn: conn} do
      stub!(%{services: [courier(:manual)]})
      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{
        "city" => "Tallinn",
        "address_line1" => "Paldiski mnt 167-6",
        "postal_code" => "10145"
      })

      assert has_element?(view, "#{ps("address-locality")}[value='Tallinn']")
      assert has_element?(view, "#{ps("address-street")}[value='Paldiski mnt']")
      assert has_element?(view, "#{ps("address-house")}[value='167']")
      assert has_element?(view, "#{ps("address-apartment")}[value='6']")
      assert has_element?(view, "#{ps("address-postcode")}[value='10145']")
      assert has_element?(view, ps("suggestion-hint"))

      # Shown, not submitted: the shopper still has to apply it.
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
      assert count_calls(:search_localities) == 0
    end

    test "an address service with a city search: the city is chosen, the form is filled in",
         %{conn: conn} do
      stub!(%{
        services: [courier(:search)],
        localities: fn _query -> {:ok, [@springfield]} end
      })

      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{
        "city" => "Springfield",
        "address_line1" => "Hauptstraße 5a",
        "postal_code" => "10145"
      })

      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")
      assert has_element?(view, "#{ps("address-house")}[value='5a']")
      assert has_element?(view, "#{ps("address-postcode")}[value='10145']")

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %Locality{id: "L1"} = destination.locality
      assert destination.address == nil
    end

    test "an address service offers the address again on the second visit of the step",
         %{conn: conn} do
      stub!(%{
        services: [courier(:search)],
        localities: fn _query -> {:ok, [@springfield]} end
      })

      {conn, cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/checkout")

      billing = %{"city" => "Springfield", "address_line1" => "Hauptstraße 5a"}
      to_shipping_step_with(view, billing)
      settle(view)
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")

      view |> element("#checkout-shipping-back") |> render_click()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      # The city is on the cart; the address was never stored, so it is offered.
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")
      assert has_element?(view, "#{ps("address-house")}[value='5a']")
      assert has_element?(view, ps("suggestion-hint"))
      assert cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:address) == nil
    end

    test "a partly stored address gets no billing blanks", %{conn: conn} do
      stub!(%{services: [courier(:manual)]})
      stored = %Destination{address: %Address{street: "Old Street"}}
      {conn, _cart, _method} = cart_session(conn, service: "courier", destination: stored)
      {:ok, view, _html} = live(conn, "/checkout")

      billing =
        Map.merge(complete_billing("US", "checkout-shipping"), %{
          "address_line1" => "Hauptstraße 5a",
          "postal_code" => "10145"
        })

      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      render_hook(view, "back_to_shipping", %{})
      view |> element(ps("change")) |> render_click()

      assert has_element?(view, "#{ps("address-street")}[value='Old Street']")
      assert has_element?(view, "#{ps("address-house")}[value='']")
      assert has_element?(view, "#{ps("address-postcode")}[value='']")
      refute has_element?(view, ps("suggestion-hint"))
    end

    test "the address fills only blank fields: the carrier's postcode of a stored city stays",
         %{conn: conn} do
      stub!(%{services: [courier(:search)]})
      stored = %Destination{locality: %Locality{id: "L1", name: "Springfield", postcode: "62701"}}
      {conn, _cart, _method} = cart_session(conn, service: "courier", destination: stored)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"address_line1" => "Hauptstraße 5a", "postal_code" => "10145"})

      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")
      assert has_element?(view, "#{ps("address-postcode")}[value='62701']")
    end

    test "a city carried over from another service still gets the address offered",
         %{conn: conn} do
      branch_service = %Service{
        key: "branch",
        label: "To a branch",
        destination: :pickup_point,
        lookup: :search
      }

      stub!(%{services: [branch_service, courier(:search)]})

      {conn, cart, _method} =
        cart_session(conn,
          services: ["branch", "courier"],
          destination: %Destination{locality: @springfield}
        )

      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield", "address_line1" => "Hauptstraße 5a"})
      assert has_element?(view, ps("locality-selected"), "Springfield")
      refute has_element?(view, ps("suggestion-hint"))

      view |> element(ps("service-courier")) |> render_click()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")
      assert has_element?(view, ps("suggestion-hint"))
      assert reload(cart).metadata["shipping_service"] == "courier"
    end

    test "a late automatic write cannot replace or clear an explicit city choice", %{conn: conn} do
      {_conn, empty, _method} = cart_session(conn)
      {:ok, suggested} = Shop.update_suggested_shipping_city(empty, @springfield)

      {:ok, manual} =
        Shop.set_cart_shipping_destination(suggested, %Destination{locality: @springfield})

      assert {:error, :invalid_destination} = Shop.update_suggested_shipping_city(empty, @kyiv)
      assert {:error, :invalid_destination} = Shop.update_suggested_shipping_city(suggested, nil)
      assert Shop.cart_shipping_destination(reload(manual)).locality.id == @springfield.id
    end

    test "an automatic write for a cart view the shopper has since changed is refused", %{
      conn: conn
    } do
      # The method changed after this cart was read (another tab picked another one).
      {_conn, cart, _method} = cart_session(conn)
      {:ok, _changed} = Shop.set_cart_shipping(cart, method!([]), "US")

      assert {:error, :invalid_destination} =
               Shop.update_suggested_shipping_city(cart, @springfield)

      assert Shop.cart_shipping_destination(reload(cart)) == nil

      # The country changed after this cart was read.
      {_conn, cart, _method} = cart_session(conn)
      {:ok, _changed} = Shop.set_cart_shipping_country(cart, "EE")

      assert {:error, :invalid_destination} =
               Shop.update_suggested_shipping_city(cart, @springfield)

      assert Shop.cart_shipping_destination(reload(cart)) == nil

      # The service changed after this cart was read.
      stub!(%{
        services: [
          %Service{key: "branch", label: "Branch", destination: :pickup_point, lookup: :search},
          %Service{key: "locker", label: "Locker", destination: :pickup_point, lookup: :search}
        ]
      })

      {_conn, cart, _method} = cart_session(conn, services: ["branch", "locker"])
      {:ok, _changed} = Shop.set_cart_shipping_service(cart, "locker")

      assert {:error, :invalid_destination} =
               Shop.update_suggested_shipping_city(cart, @springfield)

      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "billing changed to another city: the city offered before gives way to the new one",
         %{conn: conn} do
      stub!(%{
        localities: fn
          "Kyiv" -> {:ok, [@kyiv]}
          _query -> {:ok, [@springfield]}
        end
      })

      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Springfield")

      view |> element("#checkout-shipping-back") |> render_click()
      billing = Map.merge(complete_billing("US", "checkout-shipping"), %{"city" => "Kyiv"})
      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert has_element?(view, ps("suggestion-hint"))

      assert %Locality{id: "L2"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "billing changed to the same city, spelled otherwise: nothing is dropped or searched",
         %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      flush_calls(:search_localities)

      view |> element("#checkout-shipping-back") |> render_click()

      billing =
        Map.merge(complete_billing("US", "checkout-shipping"), %{"city" => " SPRINGFIELD! "})

      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert count_calls(:search_localities) == 0

      assert %Locality{id: "L1"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "billing changed to another city: a point on the cart is the shopper's and stays",
         %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      view |> element(ps("point-P1")) |> render_click()
      settle(view)

      view |> element("#checkout-shipping-back") |> render_click()
      billing = Map.merge(complete_billing("US", "checkout-shipping"), %{"city" => "Kyiv"})
      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      render_hook(view, "back_to_shipping", %{})
      settle(view)

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %PickupPoint{id: "P1"} = destination.pickup_point
      assert %Locality{id: "L1"} = destination.locality
    end

    test "a preselected delivery city matching the old billing city stays on the cart", %{
      conn: conn
    } do
      {conn, cart, _method} =
        cart_session(conn, destination: %Destination{locality: @springfield})

      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      view |> element("#checkout-shipping-back") |> render_click()
      to_shipping_step_with(view, %{"city" => "Kyiv"})
      settle(view)

      assert Shop.cart_shipping_destination(reload(cart)).locality.id == @springfield.id
      assert count_calls(:search_localities) == 0
    end

    test "billing changed, but the shopper chose their own city: it stays", %{conn: conn} do
      stub!(%{
        localities: fn
          "Kyiv" -> {:ok, [@kyiv]}
          _query -> {:ok, [@springfield]}
        end
      })

      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      view |> element(ps("locality-change")) |> render_click()
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L2")) |> render_click()
      flush_calls(:search_localities)

      view |> element("#checkout-shipping-back") |> render_click()
      billing = Map.merge(complete_billing("US", "checkout-shipping"), %{"city" => "Tartu"})
      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert count_calls(:search_localities) == 0

      assert %Locality{id: "L2"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "a pickup point typed in gets the city", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})

      assert has_element?(view, "#{ps("manual-locality")}[value='Springfield']")
      assert has_element?(view, ps("suggestion-hint"))
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "a place already on the cart wins", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn, destination: %Destination{locality: @kyiv})
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      refute has_element?(view, ps("suggestion-hint"))
      assert count_calls(:search_localities) == 0
    end

    test "a point or an address on the cart, with no city, wins too", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      stored = %Destination{pickup_point: %PickupPoint{id: "P2", name: "Locker 2"}}
      {conn, cart, _method} = cart_session(conn, destination: stored)
      {:ok, view, _html} = live(conn, "/checkout")

      billing = Map.merge(complete_billing("US", "checkout-shipping"), %{"city" => "Springfield"})
      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      render_hook(view, "back_to_shipping", %{})
      settle(view)
      view |> element(ps("change")) |> render_click()
      settle(view)

      refute has_element?(view, ps("suggestion-hint"))
      assert count_calls(:search_localities) == 0
      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %PickupPoint{id: "P2"} = destination.pickup_point
      assert destination.locality == nil
    end

    test "after the shopper changes the city, it is not offered again", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Springfield")
      flush_calls(:search_localities)

      view |> element(ps("locality-change")) |> render_click()
      assert has_element?(view, "#{ps("locality-input")}[value='']")
      refute has_element?(view, ps("suggestion-hint"))

      # The cart changes under the picker (the parent passes the new cart down);
      # the picker does not start over.
      {:ok, _cart} = Shop.add_to_cart(reload_cart_of(view), physical_product!(), 1)
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='']")
      refute has_element?(view, ps("locality-selected"))
      assert count_calls(:search_localities) == 0
    end

    test "the answer to the suggested search, after the shopper typed something else, picks nothing",
         %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      assert_receive {:locality_search, first, "Springfield"}

      # The shopper types while the suggested search is on its way.
      view |> form(ps("locality-form"), %{"q" => "Spr"}) |> render_change()

      send(first, :answer)
      assert_receive {:locality_search, second, "Spr"}, 5_000
      send(second, :answer)
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Spr']")
      assert has_element?(view, ps("locality-option-L1"))
      refute has_element?(view, ps("locality-selected"))
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "the answer to the suggested search, after a place reached the cart, changes nothing",
         %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      assert_receive {:locality_search, worker, "Springfield"}

      # Someone else (another tab) settles the place while the search is out.
      {:ok, _cart} = Shop.set_cart_shipping_destination(reload(cart), branch("P2"))
      send(view.pid, {:shipping_selected, reload_cart_of(view)})
      _ = :sys.get_state(view.pid)

      send(worker, :answer)
      settle(view)

      destination = cart |> reload() |> Shop.cart_shipping_destination()
      assert %PickupPoint{id: "P2"} = destination.pickup_point
    end

    test "the cart page offers nothing: it knows no billing address", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='']")
      refute has_element?(view, ps("suggestion-hint"))
      refute has_element?(view, ps("locality-selected"))
      assert count_calls(:search_localities) == 0
    end

    test "with shipping chosen at checkout, a guest's billing city is chosen once the method is",
         %{conn: conn} do
      PhoenixKit.Settings.update_setting_with_module(
        "shop_shipping_selection_position",
        "checkout",
        "shop"
      )

      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, method} = cart_session(conn)
      {:ok, _cart} = Shop.clear_cart_shipping(cart)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"}, picker?: false)
      refute has_element?(view, ps("locality-input"))

      view
      |> element("#checkout-shipping-method-#{method.uuid} input[type='radio']")
      |> render_click()

      settle(view)

      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, "#{ps("points")} #{ps("point-P1")}")
      assert has_element?(view, ps("suggestion-hint"))
    end

    test "a signed-in shopper's saved billing profile is offered", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})

      {conn, cart, _method} =
        user_cart_session(conn, %{"city" => "Springfield", "address_line1" => "1 Test Street"})

      {:ok, view, _html} = live(conn, "/checkout")
      settle(view)

      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, ps("suggestion-hint"))
      assert_received {:stub_called, :search_localities, ["Springfield"]}

      assert %Locality{id: "L1"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "the page before it connects fills the box and starts no search", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})

      {conn, _cart, _method} =
        user_cart_session(conn, %{"city" => "Springfield", "address_line1" => "1 Test Street"})

      html = conn |> get("/checkout") |> html_response(200)
      document = LazyHTML.from_fragment(html)

      input = LazyHTML.query(document, ps("locality-input"))
      assert LazyHTML.attribute(input, "value") == ["Springfield"]
      assert Enum.count(LazyHTML.query(document, ps("suggestion-hint"))) == 1
      # No "Searching..." that nothing will ever answer.
      assert Enum.empty?(LazyHTML.query(document, "#{ps("locality-results")} .loading"))
      assert count_calls(:search_localities) == 0
    end

    test "an address with no city has nothing to offer a city search, and says nothing",
         %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})

      {conn, _cart, _method} =
        user_cart_session(conn, %{"city" => "", "address_line1" => "1 Test Street"})

      {:ok, view, _html} = live(conn, "/checkout")
      settle(view)

      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, "#{ps("locality-input")}[value='']")
      refute has_element?(view, ps("suggestion-hint"))
      assert count_calls(:search_localities) == 0
    end

    test "a service that asks for no place gets no offer", %{conn: conn} do
      stub!(%{
        services: [%Service{key: "branch", label: "Flat", destination: :none, lookup: :search}]
      })

      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      view |> fill_billing_form(country: "US") |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      refute has_element?(view, ps("suggestion-hint"))
      refute has_element?(view, ps("locality-input"))
      assert count_calls(:search_localities) == 0
      assert cart |> reload() |> Shop.cart_shipping_destination() == nil
    end

    test "another service is a new session: the city is offered again", %{conn: conn} do
      branch_service = %Service{
        key: "branch",
        label: "To a branch",
        destination: :pickup_point,
        lookup: :search
      }

      other = %Locality{id: "L3", name: "Springfield", region: "Other region"}

      stub!(%{
        services: [branch_service, courier(:search)],
        localities: fn _query -> {:ok, [@springfield, other]} end
      })

      {conn, _cart, _method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")

      # The shopper types something else, then moves to another service.
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      assert has_element?(view, "#{ps("locality-input")}[value='Kyiv']")
      refute has_element?(view, ps("suggestion-hint"))

      view |> element(ps("service-courier")) |> render_click()
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")
      assert has_element?(view, ps("suggestion-hint"))
    end

    test "quick service switches ask the carrier no faster than the lookup interval",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 400)

      branch_service = %Service{
        key: "branch",
        label: "To a branch",
        destination: :pickup_point,
        lookup: :search
      }

      other = %Locality{id: "L3", name: "Springfield", region: "Other region"}

      stub!(%{
        services: [branch_service, courier(:search)],
        localities: fn _query -> {:ok, [@springfield, other]} end
      })

      {conn, _cart, _method} = cart_session(conn, services: ["branch", "courier"])
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert count_calls(:search_localities) == 1

      for key <- ~w(courier branch courier branch courier) do
        view |> element(ps("service-#{key}")) |> render_click()
      end

      # Five new editor sessions inside one interval: none asked at once.
      assert count_calls(:search_localities) == 0

      # The last one still gets its search, once the interval has passed.
      assert_receive {:stub_called, :search_localities, ["Springfield"]}, 3_000
      settle(view)
      assert has_element?(view, ps("locality-option-L1"))
      assert has_element?(view, ps("locality-option-L3"))
      assert count_calls(:search_localities) == 0

      # And no second, duplicate search follows it.
      refute_receive {:stub_called, :search_localities, _}, 800
    end

    test "an error answer to the suggested search shows nothing; the shopper's own still does",
         %{conn: conn} do
      stub!(%{
        localities: fn
          "Kyiv" -> {:ok, [@kyiv]}
          _query -> {:error, :rate_limited}
        end
      })

      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")
      refute has_element?(view, ps("locality-results"), "busy")
      refute has_element?(view, ps("locality-results"), "Nothing found")

      # Typing works as usual, and a search of the shopper's that fails says so.
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      assert has_element?(view, ps("locality-option-L2"))

      view |> form(ps("locality-form"), %{"q" => "Other"}) |> render_change()
      settle(view)
      assert has_element?(view, ps("locality-results"), "busy")
    end

    test "a failed automatic choice shows no error, only the list", %{conn: conn} do
      stub!(%{localities: gated_localities(self())})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield"})
      assert_receive {:locality_search, worker, "Springfield"}

      # The cart stops being active (converted in another tab) while it is out.
      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [status: "converted"])

      send(worker, :answer)
      settle(view)

      refute has_element?(view, ps("save-error"))
      assert has_element?(view, ps("locality-option-L1"))
      assert has_element?(view, "#{ps("locality-input")}[value='Springfield']")
    end

    test "the note follows what of the suggestion is on the page (address service, city search)",
         %{conn: conn} do
      other = %Locality{id: "L3", name: "Springfield", region: "Other region"}

      stub!(%{
        services: [courier(:search)],
        localities: fn
          "Kyiv" -> {:ok, [@kyiv]}
          _query -> {:ok, [@springfield, other]}
        end
      })

      {conn, _cart, _method} = cart_session(conn, service: "courier")
      {:ok, view, _html} = live(conn, "/checkout")

      to_shipping_step_with(view, %{"city" => "Springfield", "address_line1" => "Hauptstraße 5a"})
      settle(view)

      # The suggested city is in the search box.
      assert has_element?(view, ps("suggestion-hint"))

      # The shopper types their own city: the box no longer holds the suggestion,
      # and the address form, with its suggested values, is not on the page yet.
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      refute has_element?(view, ps("suggestion-hint"))

      # Choosing it brings the address form, holding the suggested street.
      view |> element(ps("locality-option-L2")) |> render_click()
      assert has_element?(view, "#{ps("address-street")}[value='Hauptstraße']")
      assert has_element?(view, ps("suggestion-hint"))

      # Changing the city takes the form away again.
      view |> element(ps("locality-change")) |> render_click()
      refute has_element?(view, ps("address-form"))
      refute has_element?(view, ps("suggestion-hint"))
    end

    test "of two saved profiles, the one the shopper selected is offered", %{conn: conn} do
      tartu = %Locality{id: "T1", name: "Tartu"}
      narva = %Locality{id: "N1", name: "Narva"}

      stub!(%{
        localities: fn
          "Narva" -> {:ok, [narva]}
          _query -> {:ok, [tartu]}
        end
      })

      {conn, cart, _method} = user_cart_session(conn, %{"city" => "Tartu"})
      user = Process.get(:picker_user)

      {:ok, second} =
        Billing.create_billing_profile(user, %{
          "first_name" => "Other",
          "last_name" => "Person",
          "email" => user.email,
          "address_line1" => "2 Other Road",
          "city" => "Narva",
          "postal_code" => "20308",
          "country" => "US"
        })

      {:ok, view, _html} = live(conn, "/checkout")
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Tartu")

      view |> element("#checkout-shipping-back") |> render_click()
      render_click(view, "select_profile", %{"profile_uuid" => second.uuid})
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Narva")

      assert %Locality{id: "N1"} =
               cart |> reload() |> Shop.cart_shipping_destination() |> Map.get(:locality)
    end

    test "a payment that asks for no billing address offers none", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})

      case Billing.get_payment_option_by_code("cod") do
        nil -> :ok
        cod -> {:ok, _} = Billing.update_payment_option(cod, %{"active" => false})
      end

      FakeProviders.use_fake_for_test()
      _stripe = ensure_payment_option("stripe", requires_billing_profile: false)

      {conn, _cart, _method} = user_cart_session(conn, %{"city" => "Springfield"}, cod?: false)
      {:ok, view, _html} = live(conn, "/checkout")
      settle(view)

      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, ps("locality-input"))
      refute has_element?(view, ps("suggestion-hint"))
      assert count_calls(:search_localities) == 0
    end
  end

  # -- helpers ----------------------------------------------------------

  defp stub!(overrides \\ %{}) do
    flush_quote_calls()

    StubProvider.put(
      Map.merge(
        %{
          notify: self(),
          localities: fn _query -> {:ok, [@springfield, @kyiv]} end,
          points: &points/3,
          quote: &quote_of/2
        },
        overrides
      )
    )
  end

  # A component socket that is not mounted: for the handlers that need no page.
  defp socket_with(assigns) do
    %Phoenix.LiveView.Socket{assigns: Map.merge(%{__changed__: %{}}, assigns)}
  end

  # A city search that waits for the test.
  defp gated_localities(test) do
    fn query ->
      send(test, {:locality_search, self(), query})

      receive do
        :answer -> {:ok, [@springfield, @kyiv]}
      end
    end
  end

  defp current_cart(view), do: :sys.get_state(view.pid).socket.assigns.cart
  defp reload_cart_of(view), do: reload(current_cart(view))

  defp count_calls(operation, count \\ 0) do
    receive do
      {:stub_called, ^operation, _args} -> count_calls(operation, count + 1)
    after
      0 -> count
    end
  end

  defp flush_calls(operation) do
    count_calls(operation)
    :ok
  end

  defp points(_locality, _service, query) do
    all = [
      %PickupPoint{
        id: "P1",
        number: "1",
        name: "Branch 1",
        address: "Soborna 1",
        kind: :branch
      },
      %PickupPoint{
        id: "P2",
        number: "2",
        name: "Locker 2",
        address: "Soborna 2",
        kind: :locker
      },
      %PickupPoint{
        id: "P3",
        number: "3",
        name: "Tiny 3",
        address: "Soborna 3",
        kind: :locker,
        limits: %{max_weight_g: 100, max_dims_mm: nil, max_declared: nil}
      }
    ]

    {:ok,
     Enum.filter(all, fn point ->
       is_nil(query) or
         String.contains?(
           String.downcase(point.name <> " " <> point.address),
           String.downcase(query)
         )
     end)}
  end

  # Points around a locality that has none of its own: each says how far it is.
  defp far_points do
    [
      %PickupPoint{id: "P1", name: "Branch 1", address: "Soborna 1", distance_m: 400},
      %PickupPoint{id: "P2", name: "Locker 2", address: "Soborna 2", distance_m: 6_700},
      %PickupPoint{id: "P3", name: "Branch 3", address: "Soborna 3"},
      %PickupPoint{id: "P4", name: "Branch 4", address: "Soborna 4", distance_m: -1}
    ]
  end

  defp quote_of(_request, ctx) do
    {:ok,
     %Quote{
       amount: Decimal.new(100),
       currency: ctx.currency,
       cod_fee: Decimal.new(20),
       eta: %{min_days: 1, max_days: 2, date: nil},
       source: :api
     }}
  end

  # A quote that waits for the test: the worker announces itself and answers
  # when told to.
  defp gated_quote(test) do
    fn request, ctx ->
      send(test, {:quote_waiting, self()})

      receive do
        :answer -> quote_of(request, ctx)
      end
    end
  end

  defp manual_branch do
    %Service{
      key: "branch",
      label: "To a branch",
      destination: :pickup_point,
      lookup: :manual,
      point_code_label: "Branch index",
      point_code_format: "[0-9]{5}"
    }
  end

  defp courier(lookup, opts \\ []),
    do: %Service{
      key: "courier",
      label: "Courier",
      destination: :address,
      lookup: lookup,
      postcode_required: Keyword.get(opts, :postcode_required, false)
    }

  defp branch(id),
    do: %Destination{
      locality: @springfield,
      pickup_point: %PickupPoint{id: id, name: "Branch #{id |> String.trim_leading("P")}"}
    }

  # A guest session whose cart holds a shippable item and the stub method
  # (no markup, so the price shown is the carrier's); optionally the place.
  defp cart_session(conn, opts \\ []) do
    method = method!(opts)
    session_id = "picker-#{System.unique_integer([:positive])}"

    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, physical_product!(), 1)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")

    # Cash on delivery is the one option a fresh database has active: the
    # checkout would pick it by itself, and the quote depends on it.
    {:ok, cart} = Shop.set_cart_payment_option(cart, ensure_payment_option("cod"))

    cart =
      case Keyword.get(opts, :destination) do
        nil ->
          cart

        destination ->
          {:ok, cart} = Shop.set_cart_shipping_destination(cart, destination)
          cart
      end

    cart =
      if opts[:quoted] do
        {:ok, cart} = Shop.quote_cart_shipping(cart)
        flush_quote_calls()
        cart
      else
        cart
      end

    session = %{"shop_session_id" => session_id, "shop_session_trusted" => true}
    Process.put(:picker_id, "shipping-picker-#{method.uuid}")
    {Plug.Test.init_test_session(conn, session), cart, method}
  end

  defp method!(opts) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Carrier #{System.unique_integer([:positive])}",
        "price" => "7.00",
        "pay_on_delivery" => Keyword.get(opts, :pay_on_delivery, false),
        "active" => true,
        "shipping_provider" => %{
          "provider" => Keyword.get(opts, :provider, "stub"),
          "service" => Keyword.get(opts, :service, "branch"),
          "services" => Keyword.get(opts, :services),
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Springfield"}},
          "pricing" => %{"markup_percent" => "0", "markup_fixed" => "0", "round_to" => "1"}
        }
      })

    method
  end

  defp physical_product! do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Picker Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    product
  end

  defp reload(cart), do: Shop.get_cart!(cart.uuid)

  # The selector of an element inside the picker of the last `cart_session`.
  defp ps(suffix), do: "##{Process.get(:picker_id)}-#{suffix}"

  # The view has caught up with everything in flight: the events the picker
  # raised, the broadcasts they caused, the carrier's answers.
  #
  # The async work is real (`start_async` around the carrier stub, plus the
  # database writes its answer leads to), so how long it takes depends on
  # what else the machine is running: the wait is generous, and returns as
  # soon as nothing is in flight.
  defp settle(view) do
    for _round <- 1..2 do
      _ = :sys.get_state(view.pid)
      render_async(view, 5_000)
    end

    :ok
  end

  # Billing filled in (the form of `complete_billing/2` with `billing` on top),
  # on to the shipping step.
  defp to_shipping_step_with(view, billing, opts \\ []) do
    billing = Map.merge(complete_billing("US", "checkout-shipping"), billing)

    view |> form("#checkout-billing-form", billing: billing) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    assert has_element?(view, "#checkout-shipping-step")
    if Keyword.get(opts, :picker?, true), do: assert(has_element?(view, ps("editor")))
    :ok
  end

  # A signed-in shopper with a saved billing profile (the default one), a
  # shippable cart and the stub method chosen, no place yet.
  defp user_cart_session(conn, profile, opts \\ []) do
    user = PhoenixKitEcommerce.DataCase.fixture_user()
    method = method!([])

    {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
    {:ok, cart} = Shop.add_to_cart(cart, physical_product!(), 1)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")

    {:ok, cart} =
      if Keyword.get(opts, :cod?, true),
        do: Shop.set_cart_payment_option(cart, ensure_payment_option("cod")),
        else: {:ok, cart}

    {:ok, _profile} =
      Billing.create_billing_profile(
        user,
        Map.merge(
          %{
            "first_name" => "Saved",
            "last_name" => "Person",
            "email" => user.email,
            "address_line1" => "9 Saved Road",
            "city" => "Tartu",
            "postal_code" => "50090",
            "country" => "US"
          },
          profile
        )
      )

    scope = fake_scope(user_uuid: user.uuid, email: user.email)
    Process.put(:picker_id, "shipping-picker-#{method.uuid}")
    Process.put(:picker_user, user)
    {Plug.Test.init_test_session(conn, %{"phoenix_kit_test_scope" => scope}), cart, method}
  end

  # Billing filled, on to the shipping step (the cart has no place yet).
  defp to_shipping_step(view) do
    view |> fill_billing_form(country: "US") |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    assert has_element?(view, "#checkout-shipping-step")
  end

  # The stored quote was fetched `minutes` ago.
  defp age_quote!(cart, minutes) do
    cart = reload(cart)
    fetched = DateTime.utc_now() |> DateTime.add(-minutes * 60, :second) |> DateTime.to_iso8601()
    entry = Map.put(cart.metadata["shipping_quote"], "fetched_at", fetched)

    cart
    |> Cart.changeset(%{metadata: Map.put(cart.metadata, "shipping_quote", entry)})
    |> Repo.update!()
  end

  defp quote_calls(count \\ 0) do
    receive do
      {:stub_called, :quote, _args} -> quote_calls(count + 1)
    after
      0 -> count
    end
  end

  defp flush_quote_calls do
    quote_calls()
    :ok
  end

  defp ensure_payment_option(code, attrs \\ []) do
    attrs = attrs |> Keyword.put(:active, true) |> Map.new(fn {k, v} -> {to_string(k), v} end)

    case Billing.get_payment_option_by_code(code) do
      nil ->
        {:ok, option} =
          Billing.create_payment_option(
            Map.merge(attrs, %{"name" => code, "code" => code, "type" => "offline"})
          )

        option

      option ->
        {:ok, option} = Billing.update_payment_option(option, attrs)
        option
    end
  end
end
