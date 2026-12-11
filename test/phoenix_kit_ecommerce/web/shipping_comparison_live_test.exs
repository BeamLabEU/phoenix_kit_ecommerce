defmodule PhoenixKitEcommerce.Web.ShippingComparisonLiveTest do
  @moduledoc """
  The list of shipping methods as a comparison, on the checkout's shipping
  step and on the cart page: tabs by what a method delivers to, the sort
  control, the "Cheapest" badge and when rows move. Tabs and sort change
  what is shown and nothing else: no carrier is asked, nothing is read or
  written.

  Providers are the `StubProvider` (registered through the application env,
  restored on exit), so this file does not run async.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipping.{Locality, PickupPoint, Quote, Service}
  alias PhoenixKitEcommerce.Test.Repo
  alias PhoenixKitEcommerce.Test.Shipping.StubProvider

  @springfield %Locality{id: "L1", name: "Springfield"}
  @kyiv %Locality{id: "L2", name: "Kyiv"}

  setup do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)
    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [StubProvider])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)
    end)

    PhoenixKit.Cache.clear(:billing_currencies)
    Repo.delete_all(Currency)
    on_exit(fn -> Currency.put_request_currency(nil) end)

    {:ok, _} =
      Billing.create_currency(%{
        code: "USD",
        name: "Dollar",
        symbol: "$",
        is_default: true,
        exchange_rate: "1.0"
      })

    PhoenixKit.Cache.clear(:billing_currencies)

    # No debounce of the estimates, no wait between the picker's lookups.
    Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 0)
    Application.put_env(:phoenix_kit_ecommerce, :shipping_lookup_interval, 0)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ecommerce, :shipping_estimate_delay)
      Application.delete_env(:phoenix_kit_ecommerce, :shipping_lookup_interval)
    end)

    position!("checkout")
    stub!(&method_price/2)
    :ok
  end

  # -- tabs ---------------------------------------------------------------

  describe "tabs" do
    test "one kind: no tabs, the sort control, every row shown", %{conn: conn} do
      [a, b] = [method!(price: "3.00"), method!(price: "2.00")]
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      refute has_element?(view, "#checkout-shipping-tabs")
      assert has_element?(view, "#checkout-shipping-sort")
      refute has_element?(view, "#checkout-shipping-method-list[role='tabpanel']")
      refute has_element?(view, "[id^='checkout-shipping-row-'][hidden]")
      assert row_ids(view, "checkout") == [a.uuid, b.uuid]
    end

    test "one method: no tabs, no sort control, no badge", %{conn: conn} do
      a = method!(price: "3.00")
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      assert has_element?(view, "#checkout-shipping-price-#{a.uuid}-estimate", "3.00")
      refute has_element?(view, "#checkout-shipping-tabs")
      refute has_element?(view, "#checkout-shipping-sort")
      refute has_element?(view, "[id^='checkout-shipping-cheapest-']")
    end

    test "two kinds: tabs with their roles, counts and lowest prices", %{conn: conn} do
      [p1, p2] = [method!(price: "2.40"), method!(price: "2.20")]
      courier = method!(price: "6.00", service: "courier")
      flat = fixed_method!("4.00")
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      assert has_element?(view, "#checkout-shipping-tabs[role='tablist']")

      for slug <- ~w(pickup courier other) do
        assert has_element?(
                 view,
                 "#checkout-shipping-tab-#{slug}[role='tab'][aria-controls='checkout-shipping-method-list']"
               )
      end

      # Nothing selected: the first tab is shown.
      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-selected='true']")
      assert has_element?(view, "#checkout-shipping-tab-courier[aria-selected='false']")
      assert has_element?(view, "#checkout-shipping-tab-pickup-count", "2")
      assert has_element?(view, "#checkout-shipping-tab-pickup-from", "2.20")
      assert has_element?(view, "#checkout-shipping-tab-courier-from", "6.00")
      assert has_element?(view, "#checkout-shipping-tab-other-from", "4.00")
      refute has_element?(view, "[id$='-selected'][id^='checkout-shipping-tab-']")

      # The list is the tab panel and the one live region; the rows a radio group.
      assert has_element?(
               view,
               "#checkout-shipping-method-list[role='tabpanel'][aria-labelledby='checkout-shipping-tab-pickup'][aria-live='polite']"
             )

      refute has_element?(view, "#checkout-shipping-method-list [aria-live]")
      assert has_element?(view, "#checkout-shipping-method-list [role='radiogroup']")

      for m <- [p1, p2],
          do: refute(has_element?(view, "#checkout-shipping-row-#{m.uuid}[hidden]"))

      for m <- [courier, flat],
          do: assert(has_element?(view, "#checkout-shipping-row-#{m.uuid}[hidden]"))
    end

    test "the tab of the selected method is shown on load, and marked", %{conn: conn} do
      _pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: courier)
      settle(view)

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-selected='true']")
      assert has_element?(view, "#checkout-shipping-tab-courier-selected")
      refute has_element?(view, "#checkout-shipping-row-#{courier.uuid}[hidden]")
      assert has_element?(view, "#checkout-shipping-method-#{courier.uuid} input[checked]")
    end

    test "a tab switch asks no carrier, reads and writes nothing, and keeps the selection",
         %{conn: conn} do
      stub!(&method_price/2, points: points())
      pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: pickup, city: "Springfield")
      settle(view)
      picker = "#checkout-shipping-row-#{pickup.uuid} #shipping-picker-#{pickup.uuid}-editor"
      assert has_element?(view, picker)
      before = current_cart(view)
      flush_calls()
      queries = attach_queries(view.pid)

      view |> element("#checkout-shipping-tab-courier") |> render_click()
      settle(view)

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-selected='true']")
      assert has_element?(view, "#checkout-shipping-row-#{pickup.uuid}[hidden]")
      refute has_element?(view, "#checkout-shipping-row-#{courier.uuid}[hidden]")
      # The selection stays, marked on its tab; its picker stays in the page.
      assert has_element?(view, "#checkout-shipping-method-#{pickup.uuid} input[checked]")
      assert has_element?(view, "#checkout-shipping-tab-pickup-selected")
      assert has_element?(view, picker)

      view |> element("#checkout-shipping-tab-pickup") |> render_click()
      settle(view)

      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-selected='true']")
      assert has_element?(view, picker)
      assert calls(:quote) == 0
      assert calls(:services) == 0
      assert calls(:search_localities) == 0
      assert calls(:list_pickup_points) == 0
      assert query_count(queries) == 0

      assert Map.take(current_cart(view), [:shipping_method_uuid, :metadata, :updated_at]) ==
               Map.take(before, [:shipping_method_uuid, :metadata, :updated_at])
    end

    test "the picker still works after a tab switch and back", %{conn: conn} do
      stub!(&method_price/2, points: points())
      pickup = method!(price: "2.00")
      _courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: pickup, city: "Springfield")
      settle(view)

      view |> element("#checkout-shipping-tab-courier") |> render_click()
      view |> element("#checkout-shipping-tab-pickup") |> render_click()
      view |> form("#checkout-deliver-to-form", %{"city" => "Kyiv"}) |> render_submit()
      settle(view)

      assert has_element?(view, "#shipping-picker-#{pickup.uuid}-locality-selected", "Kyiv")
    end

    test "a tab or sort the page does not know changes nothing", %{conn: conn} do
      _pickup = method!(price: "2.00")
      _courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      render_click(view, "shipping_tab", %{"tab" => "pickup_point"})
      render_click(view, "shipping_tab", %{})
      render_click(view, "shipping_sort", %{"sort" => "price"})
      render_click(view, "shipping_sort", %{"sort" => 1})

      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-selected='true']")
      assert has_element?(view, "#checkout-shipping-sort-recommended[aria-pressed='true']")
    end
  end

  # -- sort ---------------------------------------------------------------

  describe "sort" do
    test "lowest price reorders the rows and asks no carrier; recommended restores the order",
         %{conn: conn} do
      [a, b, c] = [method!(price: "5.00"), method!(price: "1.00"), method!(price: "3.00")]
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]
      assert has_element?(view, "#checkout-shipping-sort-recommended[aria-pressed='true']")
      flush_calls()

      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      settle(view)

      assert row_ids(view, "checkout") == [b.uuid, c.uuid, a.uuid]
      assert has_element?(view, "#checkout-shipping-sort-cheapest[aria-pressed='true']")
      assert calls(:quote) == 0

      view |> element("#checkout-shipping-sort-recommended") |> render_click()
      assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]
      assert calls(:quote) == 0
    end

    test "rows do not move while estimates arrive; once the wave settled they do, and the badge shows",
         %{conn: conn} do
      stub!(gated(self()))
      [a, b, c] = [method!(price: "5.00"), method!(price: "3.00"), method!(price: "1.00")]
      {:ok, view} = to_shipping_step(conn)
      workers = waiting(3)

      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]

      # The cheapest answers first, then the middle one: nothing moves.
      for method <- [c, b] do
        send(Map.fetch!(workers, method.uuid), :answer)
        await_estimate(view, method)
        assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]
        refute has_element?(view, "[id^='checkout-shipping-cheapest-']")
      end

      send(Map.fetch!(workers, a.uuid), :answer)
      settle(view)

      assert row_ids(view, "checkout") == [c.uuid, b.uuid, a.uuid]
      assert has_element?(view, "#checkout-shipping-cheapest-#{c.uuid}", "Cheapest")
      refute has_element?(view, "#checkout-shipping-cheapest-#{b.uuid}")
      refute has_element?(view, "#checkout-shipping-cheapest-#{a.uuid}")
    end

    test "another sort chosen while a row waits orders the rows by it at once", %{conn: conn} do
      stub!(gated(self()))
      a = method!(price: "5.00", days: {1, 1})
      b = method!(price: "1.00", days: {5, 5})
      c = method!(price: "3.00", days: {3, 3})
      {:ok, view} = to_shipping_step(conn)
      workers = waiting(3)

      for method <- [a, b] do
        send(Map.fetch!(workers, method.uuid), :answer)
        await_estimate(view, method)
      end

      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "checkout") == [b.uuid, a.uuid, c.uuid]

      view |> element("#checkout-shipping-sort-fastest") |> render_click()
      assert row_ids(view, "checkout") == [a.uuid, c.uuid, b.uuid]

      send(Map.fetch!(workers, c.uuid), :answer)
      settle(view)
    end

    test "fastest is offered only when two rows know their delivery time", %{conn: conn} do
      slow = fixed_method!("2.00", days: {4, 6})
      none = fixed_method!("3.00")
      {:ok, view} = to_shipping_step(conn)
      refute has_element?(view, "#checkout-shipping-sort-fastest")
      assert has_element?(view, "#checkout-shipping-eta-#{slow.uuid}", "4–6 days")
      refute has_element?(view, "#checkout-shipping-eta-#{none.uuid}")

      quick = fixed_method!("5.00", days: {1, 2})
      {:ok, view} = to_shipping_step(build_conn())
      assert row_ids(view, "checkout") == [slow.uuid, none.uuid, quick.uuid]

      view |> element("#checkout-shipping-sort-fastest") |> render_click()
      assert row_ids(view, "checkout") == [quick.uuid, slow.uuid, none.uuid]
    end
  end

  # -- the cart page --------------------------------------------------------

  describe "the cart page" do
    setup do
      position!("cart")
      :ok
    end

    test "the dead render shows the tab of the selected method and its rows, asking nothing",
         %{conn: conn} do
      [p1, p2] = [method!(price: "2.00"), method!(price: "3.00")]
      courier = method!(price: "6.00", service: "courier")
      conn = cart_session(conn, selected: courier, country: "US")

      html = conn |> get("/cart") |> html_response(200)
      document = LazyHTML.from_fragment(html)

      tab = LazyHTML.query(document, "#cart-shipping-tab-courier")
      assert LazyHTML.attribute(tab, "aria-selected") == ["true"]
      assert html_row_ids(document, "cart") == [p1.uuid, p2.uuid, courier.uuid]

      for {uuid, hidden} <- [{p1.uuid, [""]}, {p2.uuid, [""]}, {courier.uuid, []}] do
        assert LazyHTML.attribute(
                 LazyHTML.query(document, "#cart-shipping-row-#{uuid}"),
                 "hidden"
               ) ==
                 hidden
      end

      assert calls(:quote) == 0
    end

    test "tabs, a switch that asks nothing, the sort and the badge", %{conn: conn} do
      [p1, p2] = [method!(price: "3.00"), method!(price: "2.00")]
      courier = method!(price: "6.00", service: "courier")
      conn = cart_session(conn, selected: courier, country: "US")
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-shipping-tab-courier[aria-selected='true']")
      assert has_element?(view, "#cart-shipping-method-list[aria-live='polite']")
      refute has_element?(view, "#cart-shipping-method-list [aria-live]")
      refute has_element?(view, "[id^='cart-shipping-cheapest-']")
      flush_calls()
      queries = attach_queries(view.pid)

      view |> element("#cart-shipping-tab-pickup") |> render_click()
      assert has_element?(view, "#cart-shipping-cheapest-#{p2.uuid}")
      refute has_element?(view, "#cart-shipping-cheapest-#{p1.uuid}")
      assert has_element?(view, "#cart-shipping-method-#{courier.uuid} input[checked]")

      view |> element("#cart-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "cart") == [p2.uuid, p1.uuid, courier.uuid]

      assert calls(:quote) == 0
      assert calls(:services) == 0
      assert query_count(queries) == 0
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

  # Priced by country; the estimate is the method's own price.
  defp services do
    [
      %Service{
        key: "branch",
        label: "Branch",
        destination: :pickup_point,
        lookup: :search,
        rate_scope: :country
      },
      %Service{key: "courier", label: "Courier", destination: :address, rate_scope: :country}
    ]
  end

  defp stub!(quote, extra \\ []) do
    flush_calls()

    StubProvider.put(
      Map.merge(
        %{
          services: services(),
          quote: quote,
          notify: self(),
          localities: fn query ->
            {:ok,
             Enum.filter(
               [@springfield, @kyiv],
               &(String.downcase(&1.name) == String.downcase(query))
             )}
          end
        },
        Map.new(extra)
      )
    )
  end

  defp points do
    fn _locality, _service, _query ->
      {:ok, [%PickupPoint{id: "P1", number: "1", name: "Branch 1", kind: :branch}]}
    end
  end

  defp method_price(_request, ctx),
    do: {:ok, %Quote{amount: ctx.method.price, currency: ctx.currency}}

  # Each call waits for the test, which knows it by the method.
  defp gated(test) do
    fn request, ctx ->
      send(test, {:quote_waiting, self(), ctx.method.uuid})

      receive do
        :answer -> method_price(request, ctx)
      end
    end
  end

  defp waiting(count) do
    Map.new(1..count, fn _ ->
      assert_receive {:quote_waiting, worker, uuid}, 5_000
      {uuid, worker}
    end)
  end

  defp method!(opts) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Carrier #{System.unique_integer([:positive])}",
        "position" => System.unique_integer([:positive, :monotonic]),
        "price" => Keyword.fetch!(opts, :price),
        "estimated_days_min" => opts |> Keyword.get(:days, {nil, nil}) |> elem(0),
        "estimated_days_max" => opts |> Keyword.get(:days, {nil, nil}) |> elem(1),
        "active" => true,
        "shipping_provider" => %{
          "provider" => "stub",
          "service" => Keyword.get(opts, :service, "branch"),
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Springfield"}},
          "pricing" => %{"markup_percent" => "0", "markup_fixed" => "0", "round_to" => ""}
        }
      })

    method
  end

  defp fixed_method!(price, opts \\ []) do
    {min, max} = Keyword.get(opts, :days, {nil, nil})

    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Flat #{System.unique_integer([:positive])}",
        "position" => System.unique_integer([:positive, :monotonic]),
        "price" => price,
        "active" => true,
        "estimated_days_min" => min,
        "estimated_days_max" => max
      })

    method
  end

  # A guest whose cart holds one 25.00 physical product.
  defp cart_session(conn, opts \\ []) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Comparison Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    session_id = "comparison-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    if method = opts[:selected] do
      {:ok, _cart} = Shop.set_cart_shipping(cart, method, opts[:country])
    end

    Process.put(:cart_uuid, cart.uuid)

    Plug.Test.init_test_session(conn, %{
      "shop_session_id" => session_id,
      "shop_session_trusted" => true
    })
  end

  # Billing filled in for the US: the shipping step lists the methods.
  defp to_shipping_step(conn, opts \\ []) do
    conn = cart_session(conn, Keyword.put(opts, :country, "US"))
    {:ok, view, _html} = live(conn, "/checkout")

    billing =
      "US"
      |> complete_billing("comparison")
      |> Map.merge(if city = opts[:city], do: %{"city" => city}, else: %{})

    view |> form("#checkout-billing-form", billing: billing) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    assert has_element?(view, "#checkout-shipping-step")
    {:ok, view}
  end

  defp current_cart(_view), do: Shop.get_cart!(Process.get(:cart_uuid))

  defp settle(view) do
    for _round <- 1..3 do
      _ = :sys.get_state(view.pid)
      render_async(view, 5_000)
    end

    :ok
  end

  # The uuids of the rows, in the order of the page.
  defp row_ids(view, prefix) do
    view |> render() |> LazyHTML.from_fragment() |> html_row_ids(prefix)
  end

  defp html_row_ids(document, prefix) do
    document
    |> LazyHTML.query("[id^='#{prefix}-shipping-row-']")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "#{prefix}-shipping-row-", ""))
  end

  # Waits (without the clock) until the row shows its estimate: the wave
  # is still asking the other rows, so `settle/1` would wait for them.
  defp await_estimate(view, method, tries \\ 1_000) do
    cond do
      has_element?(view, "#checkout-shipping-price-#{method.uuid}-estimate") ->
        :ok

      tries == 0 ->
        flunk("the row #{method.uuid} never showed its estimate")

      true ->
        _ = :sys.get_state(view.pid)
        await_estimate(view, method, tries - 1)
    end
  end

  defp calls(operation, count \\ 0) do
    receive do
      {:stub_called, ^operation, _args} -> calls(operation, count + 1)
    after
      0 -> count
    end
  end

  defp flush_calls do
    for operation <- [:quote, :services, :search_localities, :list_pickup_points],
        do: calls(operation)

    :ok
  end

  # Every query the page runs from now on, but the settings the layout reads
  # on each render (the settings cache is not running in tests).
  defp attach_queries(page) do
    ref = make_ref()
    test_pid = self()
    handler = "comparison-queries-#{inspect(ref)}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == page and metadata.source != "phoenix_kit_settings",
          do: send(test_pid, {ref, :query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  defp query_count(ref, count \\ 0) do
    receive do
      {^ref, :query} -> query_count(ref, count + 1)
    after
      0 -> count
    end
  end
end
