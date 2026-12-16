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

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.{Cart, Events}
  alias PhoenixKitEcommerce.Test.Repo

  alias PhoenixKitEcommerce.Shipping.{
    Cache,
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
      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"
      # The picker, not the field, looked it up.
      assert count_calls(:search_localities) == 1
    end

    test "leaving the field stores it", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => " Kyiv "})
      settle(view)

      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"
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
      assert Shop.cart_shipping_city(reload(cart)) == nil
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

    test "events of a shape nobody sends change nothing: the stored city stays", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"

      render_hook(view, "deliver_to", %{"city" => %{"nested" => "x"}})
      render_hook(view, "deliver_to", %{})
      render_hook(view, "deliver_to", %{"value" => ["x"]})
      render_hook(view, "deliver_to_change", %{"city" => 42})
      render_hook(view, "deliver_to_change", %{})
      settle(view)

      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      refute has_element?(view, "#checkout-deliver-to-error")
    end

    test "a huge text is refused and only its first bytes are kept in the field", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      # 3 bytes a character: 256 bytes end inside one.
      huge = String.duplicate("€", 100)

      view |> form("#checkout-deliver-to-form", %{"city" => huge}) |> render_change()
      assert has_element?(view, "#checkout-deliver-to-error")

      view |> form("#checkout-deliver-to-form", %{"city" => huge}) |> render_submit()
      assert has_element?(view, "#checkout-deliver-to-error")

      draft = :sys.get_state(view.pid).socket.assigns.shipping_city.draft
      assert String.valid?(draft)
      assert byte_size(draft) <= 256
      assert draft == String.duplicate("€", 85)
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "a city sent while another step is shown is not stored", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      refute has_element?(view, "#checkout-deliver-to-form")

      render_hook(view, "deliver_to", %{"city" => "Kyiv"})
      render_hook(view, "deliver_to_change", %{"city" => "Kyiv"})

      refute Map.has_key?(reload(cart).metadata, "shipping_city")

      # Nor once the shopper went back from the shipping step.
      to_shipping_step_with(view, %{})
      view |> element("#checkout-shipping-back") |> render_click()
      render_hook(view, "deliver_to", %{"city" => "Kyiv"})
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "a cart that is no longer active says the city could not be saved", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [status: "converted"])
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()

      assert has_element?(view, "#checkout-deliver-to-error")
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "a city typed in a tab whose cart moved to another country says so", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      # Another tab moved the cart; its broadcast has not reached this one.
      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [shipping_country: "CA"])
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()

      assert has_element?(view, "#checkout-deliver-to-error", "changed in another window")
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "a failed service lookup hides the field only until the carrier answers again",
         %{conn: conn} do
      {conn, _cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      assert has_element?(view, "#checkout-deliver-to-input")

      stub!(%{services: {:error, :timeout}})
      send(view.pid, :shipping_recheck)
      settle(view)
      refute has_element?(view, "#checkout-deliver-to-form")

      stub!()
      send(view.pid, :shipping_recheck)
      settle(view)
      assert has_element?(view, "#checkout-deliver-to-input")
    end

    test "a failed lookup for a method that is not selected is asked again later",
         %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, fixed} = fixed_method!()
      {:ok, _cart} = Shop.set_cart_shipping(cart, fixed, "US")
      {:ok, _cart} = Shop.clear_cart_shipping(reload(cart))
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{}, picker?: false)
      assert has_element?(view, "#checkout-deliver-to-input")

      # The lookup failed a moment ago.
      put_city_memo(view, fn _answer -> {:failed, System.monotonic_time(:millisecond)} end)
      flush_calls(:services)
      send(view.pid, :shipping_recheck)
      settle(view)

      # Not within the retry window: no carrier asked for it, hidden.
      refute has_element?(view, "#checkout-deliver-to-form")
      assert count_calls(:services) == 0

      put_city_memo(view, fn {:failed, at} -> {:failed, at - 30_001} end)
      send(view.pid, :shipping_recheck)
      settle(view)

      assert count_calls(:services) > 0
      assert has_element?(view, "#checkout-deliver-to-input")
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
      assert Shop.cart_shipping_city(cart) == "Kyiv"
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
      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"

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

      assert Shop.cart_shipping_city(reload(cart)) == nil
      assert has_element?(view, "#checkout-deliver-to-input[value='Springfield']")
      assert has_element?(view, ps("locality-selected"), "Springfield")
      assert has_element?(view, ps("suggestion-hint"))
    end

    test "what was being typed gives way to a city picked in the picker", %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      # A change that reaches the page late, after the field was left.
      view |> form("#checkout-deliver-to-form", %{"city" => "Ky"}) |> render_change()
      assert has_element?(view, "#checkout-deliver-to-input[value='Ky']")

      view |> element(ps("locality-change")) |> render_click()
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)
      view |> element(ps("locality-option-L2")) |> render_click()
      settle(view)

      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
    end

    test "the text typed over a city changed elsewhere, arriving late, is not stored",
         %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      view |> form("#checkout-deliver-to-form", %{"city" => "Ky"}) |> render_change()

      # Another tab names Tartu; this tab's debounced change and blur come after.
      {:ok, _cart} = Shop.set_cart_shipping_city(reload(cart), "Tartu")
      settle(view)
      assert has_element?(view, "#checkout-deliver-to-input[value='Tartu']")

      view |> form("#checkout-deliver-to-form", %{"city" => "Ky"}) |> render_change()
      assert has_element?(view, "#checkout-deliver-to-input[value='Tartu']")
      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => "Ky"})
      settle(view)
      assert Shop.cart_shipping_city(reload(cart)) == "Tartu"

      # Something typed afterwards is the shopper's again.
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_change()
      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => "Kyiv"})
      settle(view)
      assert Shop.cart_shipping_city(reload(cart)) == "Kyiv"
    end

    test "a late change equal to the stored city leaves no draft behind", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})

      view |> element("#checkout-deliver-to-input") |> render_blur(%{"value" => "Kyiv"})
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_change()
      assert :sys.get_state(view.pid).socket.assigns.shipping_city.draft == nil

      {:ok, _cart} = Shop.set_cart_shipping_city(reload(cart), "Tartu")
      settle(view)
      assert has_element?(view, "#checkout-deliver-to-input[value='Tartu']")
    end

    test "a refused save of a picker whose cart moved on says so and rechecks",
         %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      view |> form(ps("locality-form"), %{"q" => "Kyiv"}) |> render_change()
      settle(view)

      # Another tab moved the cart; its broadcast has not reached this one.
      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [shipping_country: "CA"])
      flush_calls(:services)

      view |> element(ps("locality-option-L2")) |> render_click()
      settle(view)

      assert has_element?(view, ps("save-error"), "changed in another window")
      assert count_calls(:services) > 0
      assert Shop.cart_shipping_destination(reload(cart)) == nil
    end

    test "a refused save of a point says so and rechecks", %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn)
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{})
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      assert has_element?(view, ps("point-P1"))

      Repo.update_all(from(c in Cart, where: c.uuid == ^cart.uuid), set: [shipping_country: "CA"])
      flush_calls(:services)

      view |> element(ps("point-P1")) |> render_click()
      settle(view)

      assert has_element?(view, ps("save-error"), "changed in another window")
      assert count_calls(:services) > 0
      assert Shop.cart_shipping_destination(reload(cart)).pickup_point == nil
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

  describe "a place picked under the billing city" do
    test "named with more words by its provider: the next method still gets the billing city",
         %{conn: conn} do
      # Provider A calls the town "Springfield town", provider B "Springfield".
      stub!(%{
        localities: fn query, ctx ->
          name = if ctx.provider.key() == "stub", do: "Springfield town", else: "Springfield"

          if String.downcase(query) == "springfield",
            do: {:ok, [%Locality{id: "#{ctx.provider.key()}-1", name: name}]},
            else: {:ok, []}
        end
      })

      {conn, cart, _a} = cart_session(conn)
      b = method!(provider: "country_stub")
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      # Not the same name, so A's answer is not chosen for the shopper.
      assert Shop.cart_shipping_destination(reload(cart)) == nil
      view |> element(ps("locality-option-stub-1")) |> render_click()
      settle(view)

      assert %Locality{name: "Springfield town"} =
               Shop.cart_shipping_destination(reload(cart)).locality

      assert Shop.cart_shipping_city(reload(cart)) == "Springfield"

      view
      |> element("#checkout-shipping-method-#{b.uuid} input[type='radio']")
      |> render_click()

      settle(view)

      # B is searched by the billing city and finds its own town.
      Process.put(:picker_id, "shipping-picker-#{b.uuid}")
      assert has_element?(view, "#checkout-deliver-to-input[value='Springfield']")
      assert has_element?(view, ps("locality-selected"), "Springfield")

      assert %Locality{id: "country_stub-1"} =
               Shop.cart_shipping_destination(reload(cart)).locality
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
      assert Shop.cart_shipping_city(reload(cart)) == "Pärnu"
    end

    test "a place of the country the cart left is not shown as the city", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)

      {:ok, cart} =
        Shop.set_cart_shipping_destination(cart, %Destination{
          locality: %Locality{id: "L1", name: "Springfield", country: "US"},
          pickup_point: %PickupPoint{id: "P1", name: "Branch 1"}
        })

      {:ok, view, _html} = live(conn, "/cart")
      assert has_element?(view, "#cart-deliver-to-input[value='Springfield']")

      {:ok, _cart} = Shop.set_cart_shipping_country(cart, "CA")
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-deliver-to-country", "Canada")
      assert has_element?(view, "#cart-deliver-to-input[value='']")
      # What is stored is left as it was.
      assert Shop.cart_shipping_destination(reload(cart)).pickup_point.id == "P1"
    end

    test "a cart with no country: a city typed is stored for none, then for the first",
         %{conn: conn} do
      stub!(%{localities: by_name([@springfield, @kyiv])})
      {conn, cart, _method} = cart_session(conn, country: nil)
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-deliver-to-input")
      refute has_element?(view, "#cart-deliver-to-country")

      view |> form("#cart-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)
      assert reload(cart).metadata["shipping_city"] == %{"name" => "Kyiv", "country" => nil}

      # The checkout's billing country is the first one the cart gets.
      position!("checkout")
      {:ok, view, _html} = live(conn, "/checkout")
      to_shipping_step_with(view, %{"city" => "Springfield"})
      settle(view)

      assert reload(cart).metadata["shipping_city"] == %{"name" => "Kyiv", "country" => "US"}
      assert has_element?(view, "#checkout-deliver-to-input[value='Kyiv']")
    end

    test "a cart with no country shows the city of a place of any country", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn, country: nil)

      {:ok, _cart} =
        Shop.set_cart_shipping_destination(cart, %Destination{
          locality: %Locality{id: "L1", name: "Springfield", country: "US"},
          pickup_point: %PickupPoint{id: "P1", name: "Branch 1"}
        })

      {:ok, view, _html} = live(conn, "/cart")
      assert has_element?(view, "#cart-deliver-to-input[value='Springfield']")
    end

    test "a cart with no country and no method that takes a place shows no field",
         %{conn: conn} do
      stub!(%{services: [%Service{key: "branch", label: "Flat", destination: :none}]})
      {conn, cart, _method} = cart_session(conn, country: nil)
      {:ok, view, _html} = live(conn, "/cart")

      assert has_element?(view, "#cart-shipping-method-list")
      refute has_element?(view, "#cart-deliver-to-form")

      # A field that is not shown stores nothing.
      render_hook(view, "deliver_to", %{"city" => "Kyiv"})
      refute Map.has_key?(reload(cart).metadata, "shipping_city")
    end

    test "the page before it connects shows the stored city and asks nothing", %{conn: conn} do
      {conn, cart, _method} = cart_session(conn)
      {:ok, _cart} = Shop.set_cart_shipping_city(cart, "Kyiv")
      flush_calls(:search_localities)

      html = conn |> get("/cart") |> html_response(200)
      document = LazyHTML.from_fragment(html)

      input = LazyHTML.query(document, "#cart-deliver-to-input")
      assert LazyHTML.attribute(input, "value") == ["Kyiv"]
      assert count_calls(:search_localities) == 0
    end
  end

  describe "the estimates of the list" do
    test "a hanging provider is waited for once per 30 s, by the estimates and the field together",
         %{conn: conn} do
      start_supervised!(Cache)
      position!("cart")
      stub!(%{services: scoped_services(:country), modes: %{services: :hang}})
      {conn, cart, _method} = cart_session(conn)
      # A flat rate selected: no picker; every carrier method is a listed one.
      {:ok, flat} = fixed_method!()
      {:ok, _cart} = Shop.set_cart_shipping(cart, flat, "US")
      _others = [method!(), method!()]
      flush_calls(:services)

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)
      assert has_element?(view, "#cart-shipping-method-list")

      # The dead render, the connected page, its field and its estimates:
      # one lookup of the provider, which timed out; none of three methods
      # gets an estimate.
      assert count_calls(:services) == 1
      assert quote_calls() == 0
    end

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

  # Rewrites every answer the page remembers of the methods' services.
  defp put_city_memo(view, fun) do
    :sys.replace_state(view.pid, fn %{socket: socket} = state ->
      memo =
        Map.new(socket.assigns.shipping_city.memo, fn {key, answer} -> {key, fun.(answer)} end)

      %{state | socket: put_in(socket.assigns.shipping_city.memo, memo)}
    end)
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

  defp cart_session(conn, opts \\ []) do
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
    {:ok, cart} = Shop.set_cart_shipping(cart, method, Keyword.get(opts, :country, "US"))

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
