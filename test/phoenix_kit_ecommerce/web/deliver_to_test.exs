defmodule PhoenixKitEcommerce.Web.DeliverToTest do
  @moduledoc """
  The "Deliver to" field above the shipping methods of the checkout and the
  cart page: when it is shown, what it stores and when, how the selected
  method's picker follows it (and it the picker), a switch to a method of
  another provider, and what it does to the estimates of the list.

  Providers are the `StubProvider` and the `CountryProvider` (registered
  through the application env, restored on exit), so this file does not run
  async.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Events

  alias PhoenixKitEcommerce.Shipping.{
    CartQuote,
    Destination,
    Locality,
    PickupPoint,
    Quote,
    Service
  }

  alias PhoenixKitEcommerce.Test.Shipping.{CountryProvider, StubProvider}

  @springfield %Locality{id: "L1", name: "Springfield"}
  @kyiv %Locality{id: "L2", name: "Kyiv"}

  setup do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)

    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [
      StubProvider,
      CountryProvider
    ])

    Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 0)
    Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 0)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)

      Application.delete_env(:phoenix_kit_ecommerce, :shipping_lookup_interval)
      Application.delete_env(:phoenix_kit_ecommerce, :shipping_estimate_delay)
    end)

    position!("checkout")
    stub!()
    :ok
  end

  describe "the field on the checkout's shipping step" do
    test "sits above the methods, labelled, with the cart's country beside it", %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert has_element?(view, "#checkout-deliver-to-form + #checkout-shipping-method-list")
      assert has_element?(view, "label[for='checkout-deliver-to-input']", "Deliver to")
      assert has_element?(view, "#checkout-deliver-to-input[value='Springfield']")
      assert has_element?(view, "#checkout-deliver-to-input[maxlength='64']")
      # Typing is debounced; leaving the field stores it.
      assert has_element?(view, "#checkout-deliver-to-input[phx-debounce='400']")
      assert has_element?(view, "#checkout-deliver-to-input[phx-blur='deliver_to']")
      assert has_element?(view, "#checkout-deliver-to-form[phx-submit='deliver_to']")
      assert has_element?(view, "#checkout-deliver-to-country", "United States")

      assert has_element?(
               view,
               "#checkout-deliver-to-input[aria-describedby='checkout-deliver-to-country']"
             )
    end

    test "is not shown when no method of the list asks for a city", %{conn: conn} do
      stub!(%{services: [%Service{key: "branch", label: "Flat", destination: :none}]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, _fixed} = fixed_method!()
      {:ok, _cart} = Shop.clear_cart_shipping(cart)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{}, picker?: false)

      assert has_element?(view, "#checkout-shipping-method-list")
      refute has_element?(view, "#checkout-deliver-to-form")
    end

    test "is shown when a method that is not selected asks for a city", %{conn: conn} do
      {conn, cart, method} = cart_session(conn)
      {:ok, fixed} = fixed_method!()
      {:ok, _cart} = Shop.set_cart_shipping(cart, fixed, "US")
      {:ok, _cart} = Shop.clear_cart_shipping(reload(cart))

      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{}, picker?: false)
      assert has_element?(view, "#checkout-shipping-method-#{method.uuid}")
      assert has_element?(view, "#checkout-deliver-to-input")

      # A method that asks for no place, selected, does not hide it.
      view
      |> element("#checkout-shipping-method-#{fixed.uuid} input[type='radio']")
      |> render_click()

      assert has_element?(view, "#checkout-deliver-to-input")
    end

    test "typing stores nothing and asks no carrier; Enter stores it once", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, []} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      settle(view)
      Events.subscribe_to_session_cart(cart.session_id)
      flush_calls(:search_localities)

      for text <- ["K", "Ky", "Kyi", "Kyiv"] do
        view |> form("#checkout-deliver-to-form", %{"city" => text}) |> render_change()
      end

      settle(view)
      refute_received {:shipping_selected, _}
      assert count_calls(:search_localities) == 0
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
      # What is typed is kept.
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert_received {:shipping_selected, _}
      refute_received {:shipping_selected, _}
      assert Shop.cart_preferred_city(reload(cart)) == "Kyiv"
      # The picker, not the field, looked it up.
      assert count_calls(:search_localities) == 1
    end

    test "leaving the field stores it", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => " Kyiv "})
      settle(view)

      assert Shop.cart_preferred_city(reload(cart)) == "Kyiv"
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
    end

    test "passing through the field stores nothing: the billing city stays the billing's",
         %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, [@springfield]} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      Events.subscribe_to_session_cart(cart.session_id)

      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => "Springfield"})
      view |> form("#checkout-deliver-to-form", %{"city" => "Springfield "}) |> render_submit()

      refute_received {:shipping_selected, _}
      assert Shop.cart_preferred_city(reload(cart)) == nil
    end

    test "shows the billing city while no place is found for it", %{conn: conn} do
      stub!(%{localities: fn _query -> {:ok, []} end})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Nowhere"})
      settle(view)

      assert Shop.cart_shipping_destination(reload(cart)) == nil
      assert has_element?(view, "#checkout-deliver-to-input[value='Nowhere']")
      assert has_element?(view, "#{ps("locality-input")}[value='Nowhere']")
    end

    test "a text that is no city is refused in the field, with nothing stored", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> form("#checkout-deliver-to-form", %{"city" => "!!!"}) |> render_change()
      assert has_element?(view, "#checkout-deliver-to-error")
      assert has_element?(view, "#checkout-deliver-to-input[aria-invalid='true']")

      view |> form("#checkout-deliver-to-form", %{"city" => "!!!"}) |> render_submit()
      assert has_element?(view, "#checkout-deliver-to-error")
      assert has_element?(view, "#checkout-deliver-to-input[value='!!!']")
      refute Map.has_key?(reload(cart).metadata, "shipping_city")

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      refute has_element?(view, "#checkout-deliver-to-error")
    end

    test "events of a shape nobody sends are ignored", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      render_hook(view, "deliver_to", %{"city" => %{"nested" => "x"}})
      render_hook(view, "deliver_to", %{})
      render_hook(view, "deliver_to_change", %{"city" => 42})

      assert render(view) =~ "checkout-deliver-to-input"
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end
  end

  describe "the field and the selected method's picker" do
    test "a city typed in: the only one of that name is chosen and its points listed",
         %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Springfield")

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert has_element?(view, "#{ps("points")} #{ps("point-P1")}")
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      # The shopper's own city is not announced as the billing address.
      refute has_element?(view, ps("suggestion-hint"))

      cart = reload(cart)
      assert %Locality{id: "L2"} = Shop.cart_shipping_destination(cart).locality
      # Chosen for the shopper, as a billing city is.
      assert CartQuote.suggested?(cart.metadata)
      assert Shop.cart_preferred_city(cart) == "Kyiv"
    end

    test "several cities of that name, or none: the picker's search holds the city",
         %{conn: conn} do
      other = %Locality{id: "L3", name: "Kyiv", region: "Elsewhere"}

      stub!(%{
        localities: fn
          "Kyiv" -> {:ok, [@kyiv, other]}
          _query -> {:ok, []}
        end
      })

      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Kyiv']")
      assert has_element?(view, ps("locality-option-L2"))
      assert has_element?(view, ps("locality-option-L3"))
      refute has_element?(view, ps("locality-selected"))
      assert Shop.cart_shipping_destination(reload(cart)) == nil

      view |> form("#checkout-deliver-to-form", %{"city" => "Nowhere"}) |> render_submit()
      settle(view)

      assert has_element?(view, "#{ps("locality-input")}[value='Nowhere']")
      assert has_element?(view, ps("locality-results"), "Nothing found")
    end

    test "a service that takes the city typed in gets it in its field", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert has_element?(view, "#{ps("manual-locality")}[value='Kyiv']")
      refute has_element?(view, ps("suggestion-hint"))
      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "a city picked in the picker shows in the field and becomes the order's",
         %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      view |> element(ps("locality-change")) |> render_click()
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L2")) |> render_click()
      settle(view)

      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert Shop.cart_preferred_city(reload(cart)) == "Kyiv"

      # The point picked keeps both on the same city.
      view |> element(ps("point-P1")) |> render_click()
      settle(view)
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      assert has_element?(view, ps("destination-summary"), "Kyiv")
    end

    test "clearing the field falls back to the billing city", %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Kyiv")

      view |> form("#checkout-deliver-to-form", %{"city" => ""}) |> render_submit()
      settle(view)

      assert Shop.cart_preferred_city(reload(cart)) == nil
      assert has_element?(view, "#checkout-deliver-to-input[value='Springfield']")
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, ps("suggestion-hint"))
    end

    test "a new billing city does not replace the city the shopper typed", %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      flush_calls(:search_localities)
      view |> element("#checkout-shipping-back") |> render_click()
      to_shipping_step_with(view, %{"city" => "Tartu"})
      settle(view)

      # The city found for the shopper's own city stays: nothing to look up.
      assert count_calls(:search_localities) == 0

      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert %Locality{id: "L2"} = Shop.cart_shipping_destination(reload(cart)).locality
    end
  end

  describe "a switch to a method of another provider" do
    test "the new method's picker looks the city up; the old point is not carried",
         %{conn: conn} do
      stub!(%{localities: by_provider()})
      {conn, cart, a} = cart_session(conn)
      b = method!(provider: "country_stub")
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      view |> element(ps("point-P1")) |> render_click()
      settle(view)
      assert %PickupPoint{id: "P1"} = Shop.cart_shipping_destination(reload(cart)).pickup_point

      view
      |> element("#checkout-shipping-method-#{b.uuid} input[type='radio']")
      |> render_click()

      settle(view)

      Process.put(:picker_id, "shipping-picker-#{b.uuid}")
      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")

      destination = Shop.cart_shipping_destination(reload(cart))
      assert %Locality{id: "country_stub-Kyiv"} = destination.locality
      assert destination.pickup_point == nil

      # And back: A looks it up with its own provider again.
      view
      |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']")
      |> render_click()

      settle(view)
      assert %Locality{id: "stub-Kyiv"} = Shop.cart_shipping_destination(reload(cart)).locality
    end
  end

  describe "the cart page" do
    setup do
      position!("cart")
      :ok
    end

    test "has the field; a city typed in is looked up by the picker", %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-deliver-to-form + #cart-shipping-method-list")
      assert has_element?(view, "#cart-deliver-to-input[value='']")
      assert has_element?(view, "#cart-deliver-to-country", "United States")

      view |> form("#cart-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert has_element?(view, ps("locality-selected"), "Kyiv")
      assert %Locality{id: "L2"} = Shop.cart_shipping_destination(reload(cart)).locality
    end

    test "a place typed into the picker makes its city the field's", %{conn: conn} do
      stub!(%{services: [manual_branch()]})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/cart")
      assert has_element?(view, "#cart-deliver-to-input[value='']")

      view
      |> form(ps("manual-form"), %{"manual" => %{"locality" => "Pärnu", "point" => "36000"}})
      |> render_submit()

      settle(view)

      assert has_element?(view, "#cart-deliver-to-input[value='Pärnu']")
      assert Shop.cart_preferred_city(reload(cart)) == "Pärnu"
    end

    test "the page before it connects shows the stored city and asks nothing", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, _cart} = Shop.set_cart_preferred_city(cart, "Kyiv")
      flush_calls(:search_localities)

      html = conn |> get("/cart") |> html_response(200)
      document = LazyHTML.from_fragment(html)

      input = LazyHTML.query(document, "#cart-deliver-to-input")
      assert LazyHTML.attribute(input, "value") == ["Kyiv"]
      assert count_calls(:search_localities) == 0
    end
  end

  describe "the estimates of the list" do
    test "rows priced by country are not asked again for another city", %{conn: conn} do
      stub!(%{services: scoped_services(:country), localities: by_name([@springfield, @kyiv])})
      {conn, _cart, _method} = cart_session(conn)
      _other = method!()
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert quote_calls() == 2

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      assert has_element?(view, ps("locality-selected"), "Kyiv")

      assert quote_calls() == 0
    end

    test "the selected row priced by locality is asked again with the new city's", %{conn: conn} do
      stub!(%{services: scoped_services(:locality), localities: by_name([@springfield, @kyiv])})
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)
      assert [%{destination: %Destination{locality: %Locality{id: "L1"}}} | _] = quote_requests()

      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert [%{destination: destination}] = quote_requests()
      assert %Destination{locality: %Locality{id: "L2"}, pickup_point: nil} = destination
    end
  end

  # -- helpers ----------------------------------------------------------

  defp position!(value) do
    PhoenixKit.Settings.update_setting_with_module(
      "shop_shipping_selection_position",
      value,
      "shop"
    )
  end

  defp stub!(overrides \\ %{}) do
    flush_calls(:quote)

    StubProvider.put(
      Map.merge(
        %{
          notify: self(),
          localities: by_name([@springfield, @kyiv]),
          points: fn _locality, _service, _query ->
            {:ok, [%PickupPoint{id: "P1", number: "1", name: "Branch 1", kind: :branch}]}
          end,
          quote: fn _request, ctx ->
            {:ok, %Quote{amount: Decimal.new(5), currency: ctx.currency, source: :api}}
          end
        },
        overrides
      )
    )
  end

  # The cities of `localities` whose name the query is.
  defp by_name(localities) do
    fn query ->
      {:ok, Enum.filter(localities, &(String.downcase(&1.name) == String.downcase(query)))}
    end
  end

  # Each provider knows a city by an id of its own.
  defp by_provider do
    fn query, ctx ->
      {:ok, [%Locality{id: "#{ctx.provider.key()}-#{query}", name: query}]}
    end
  end

  defp scoped_services(scope) do
    [
      %Service{
        key: "branch",
        label: "Branch",
        destination: :pickup_point,
        lookup: :search,
        rate_scope: scope
      }
    ]
  end

  defp manual_branch do
    %Service{
      key: "branch",
      label: "To a branch",
      destination: :pickup_point,
      lookup: :manual,
      point_code_label: "Branch index"
    }
  end

  defp fixed_method! do
    Shop.create_shipping_method(%{
      "name" => "Flat #{System.unique_integer([:positive])}",
      "price" => "3.00",
      "active" => true
    })
  end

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

  defp quote_calls, do: count_calls(:quote)

  # The requests of the quotes asked so far.
  defp quote_requests(requests \\ []) do
    receive do
      {:stub_called, :quote, [request]} -> quote_requests([request | requests])
    after
      0 -> Enum.reverse(requests)
    end
  end

  defp method!(opts \\ []) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Carrier #{System.unique_integer([:positive])}",
        "price" => "7.00",
        "active" => true,
        "shipping_provider" => %{
          "provider" => Keyword.get(opts, :provider, "stub"),
          "service" => "branch",
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Springfield"}},
          "pricing" => %{"markup_percent" => "0", "markup_fixed" => "0", "round_to" => "1"}
        }
      })

    method
  end

  defp cart_session(conn) do
    method = method!()
    session_id = "deliver-to-#{System.unique_integer([:positive])}"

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

    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")

    session = %{"shop_session_id" => session_id, "shop_session_trusted" => true}
    Process.put(:picker_id, "shipping-picker-#{method.uuid}")
    {Plug.Test.init_test_session(conn, session), cart, method}
  end

  defp reload(cart), do: Shop.get_cart!(cart.uuid)

  defp ps(suffix), do: "##{Process.get(:picker_id)}-#{suffix}"

  defp settle(view) do
    for _round <- 1..3 do
      _ = :sys.get_state(view.pid)
      render_async(view, 5_000)
    end

    :ok
  end

  defp to_shipping_step_with(view, billing, opts \\ []) do
    billing = Map.merge(complete_billing("US", "deliver-to"), billing)

    view |> form("#checkout-billing-form", billing: billing) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    assert has_element?(view, "#checkout-shipping-step")
    if Keyword.get(opts, :picker?, true), do: assert(has_element?(view, ps("editor")))
    :ok
  end
end
