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

      # Toggle buttons in a labelled group, not ARIA tabs (no arrow keys
      # without hooks); the label is not the picker's "Delivery type".
      assert has_element?(
               view,
               "#checkout-shipping-tabs[role='group'][aria-label='Filter by delivery type']"
             )

      refute has_element?(view, "[role='tablist'], [role='tab'], [role='tabpanel']")

      for slug <- ~w(pickup courier other) do
        assert has_element?(view, "button#checkout-shipping-tab-#{slug}[aria-pressed]")
      end

      # Nothing selected: the first tab is shown.
      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-pressed='true']")
      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='false']")
      assert has_element?(view, "#checkout-shipping-tab-pickup-count", "2")
      assert has_element?(view, "#checkout-shipping-tab-pickup-from", "2.20")
      assert has_element?(view, "#checkout-shipping-tab-courier-from", "6.00")
      assert has_element?(view, "#checkout-shipping-tab-other-from", "4.00")
      refute has_element?(view, "[id$='-selected'][id^='checkout-shipping-tab-']")

      # The list is a labelled group whose children are the rows; the one
      # live region is the status line, so a switch does not read the list.
      assert has_element?(
               view,
               "#checkout-shipping-method-list[role='group'][aria-label='Shipping method']"
             )

      assert has_element?(view, "#checkout-shipping-status[role='status'][aria-live='polite']")
      refute has_element?(view, "#checkout-shipping-method-list[aria-live]")
      refute has_element?(view, "#checkout-shipping-method-list [aria-live]")

      for m <- [p1, p2, courier, flat],
          do:
            assert(
              has_element?(
                view,
                "#checkout-shipping-method-list > #checkout-shipping-row-#{m.uuid}"
              )
            )

      # Each group has its own radio name, so the group shown always has a
      # Tab stop; the click sends the method alone.
      for {m, slug} <- [{p1, "pickup"}, {p2, "pickup"}, {courier, "courier"}, {flat, "other"}] do
        assert has_element?(
                 view,
                 "#checkout-shipping-method-#{m.uuid} input[type='radio'][name='checkout_shipping-#{slug}'][phx-click='select_checkout_shipping'][phx-value-method_uuid='#{m.uuid}']"
               )
      end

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

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")

      assert has_element?(view, "#checkout-shipping-tab-courier-selected[aria-hidden='true']")

      # The label first, then what it is to the shopper.
      assert has_element?(
               view,
               "#checkout-shipping-tab-courier-selected + span:not(.sr-only) + .sr-only",
               "(your choice)"
             )

      refute has_element?(view, "#checkout-shipping-row-#{courier.uuid}[hidden]")
      assert has_element?(view, "#checkout-shipping-method-#{courier.uuid} input[checked]")
      refute has_element?(view, "#checkout-shipping-choice")
    end

    test "choosing across tabs and back leaves exactly one radio checked", %{conn: conn} do
      pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: pickup)
      settle(view)

      for method <- [courier, pickup] do
        view |> element("#checkout-shipping-method-#{method.uuid} input") |> render_click()
        settle(view)

        assert checked_radios(view, "checkout") == [method.uuid]
        assert current_cart(view).shipping_method_uuid == method.uuid
      end
    end

    test "a method that can no longer be chosen says so, and keeps the selection", %{conn: conn} do
      pickup = method!(price: "2.00")
      _courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: pickup)
      settle(view)
      refute has_element?(view, "#test-flash-error")

      # A method no longer listed (an admin turned it off since the list
      # rendered), clicked twice: each time the radios are rendered anew, so
      # the browser's checked radio is patched back to the selection (the
      # flash alone changes nothing the second time).
      stale = UUIDv7.generate()

      renders =
        for _click <- 1..2 do
          render_click(view, "select_checkout_shipping", %{"method_uuid" => stale})

          assert has_element?(view, "#test-flash-error", "Failed to set shipping method")
          assert checked_radios(view, "checkout") == [pickup.uuid]
          radio_renders(view, "checkout")
        end

      assert [first, second] = renders
      assert first != second
      assert current_cart(view).shipping_method_uuid == pickup.uuid
    end

    test "the selected method in a hidden tab: a line names it, and a button shows its tab",
         %{conn: conn} do
      _pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      _flat = fixed_method!("4.00")
      {:ok, view} = to_shipping_step(conn, selected: courier)
      settle(view)

      # From the third tab, so the button must name the courier tab itself.
      view |> element("#checkout-shipping-tab-other") |> render_click()

      assert has_element?(view, "#checkout-shipping-choice", "Your choice: #{courier.name}")
      assert has_element?(view, "#checkout-shipping-choice-price", "6.00")

      # The button names its group, and leaves the focus on that group's
      # button: the line it sits in goes away once the group shows.
      show = "#checkout-shipping-choice-show"
      assert has_element?(view, "#{show}[aria-label='Show the Courier options']", "Show")

      assert ["focus", %{"to" => "#checkout-shipping-tab-courier"}] in js_ops(view, show)

      view |> element(show) |> render_click()

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")
      refute has_element?(view, "#checkout-shipping-choice")
    end

    test "choosing a method in another tab's kind, or another service in the picker, shows its tab",
         %{conn: conn} do
      stub!(&method_price/2, points: points())
      pickup = method!(price: "2.00", services: ["branch", "courier"])
      _branch = method!(price: "2.50")
      courier = method!(price: "6.00", service: "courier")
      {:ok, view} = to_shipping_step(conn, selected: pickup, city: "Springfield")
      settle(view)
      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-pressed='true']")

      # The shopper looks at the couriers, then goes back to pickup points.
      view |> element("#checkout-shipping-tab-courier") |> render_click()
      view |> element("#checkout-shipping-tab-pickup") |> render_click()

      # The picker switches the selected method to its courier service: the
      # method now delivers to an address, so its tab is the courier one.
      view
      |> element("#shipping-picker-#{pickup.uuid}-service-courier")
      |> render_click()

      settle(view)

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")
      refute has_element?(view, "#checkout-shipping-row-#{pickup.uuid}[hidden]")
      assert has_element?(view, "#checkout-shipping-tab-courier-count", "2")
      refute has_element?(view, "#checkout-shipping-choice")

      # Another method selected, while the shopper looks at another tab.
      view |> element("#checkout-shipping-tab-pickup") |> render_click()
      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-pressed='true']")
      view |> element("#checkout-shipping-method-#{courier.uuid} input") |> render_click()
      settle(view)
      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")
    end

    test "the list changes under the tab shown or the selected method", %{conn: conn} do
      pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      other = fixed_method!("4.00")
      {:ok, view} = to_shipping_step(conn, selected: pickup)
      settle(view)

      # The shopper looks at the couriers; the courier method goes away.
      view |> element("#checkout-shipping-tab-courier") |> render_click()
      {:ok, _} = Shop.update_shipping_method(courier, %{"active" => false})
      relist(view)

      refute has_element?(view, "#checkout-shipping-tab-courier")
      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-pressed='true']")
      refute has_element?(view, "#checkout-shipping-choice")

      # The selected method goes away: the first tab, no line for a choice
      # that is not listed.
      view |> element("#checkout-shipping-tab-other") |> render_click()
      view |> element("#checkout-shipping-tab-pickup") |> render_click()
      {:ok, _} = Shop.update_shipping_method(pickup, %{"active" => false})
      relist(view)

      refute has_element?(view, "#checkout-shipping-tabs")
      refute has_element?(view, "#checkout-shipping-choice")
      assert row_ids(view, "checkout") == [other.uuid]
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

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")
      assert has_element?(view, "#checkout-shipping-row-#{pickup.uuid}[hidden]")
      refute has_element?(view, "#checkout-shipping-row-#{courier.uuid}[hidden]")
      # The selection stays, marked on its tab; its picker stays in the page.
      assert has_element?(view, "#checkout-shipping-method-#{pickup.uuid} input[checked]")
      assert has_element?(view, "#checkout-shipping-tab-pickup-selected")
      assert has_element?(view, picker)

      view |> element("#checkout-shipping-tab-pickup") |> render_click()
      settle(view)

      assert has_element?(view, "#checkout-shipping-tab-pickup[aria-pressed='true']")
      assert has_element?(view, picker)
      assert calls(:quote) == 0
      assert calls(:services) == 0
      assert calls(:search_localities) == 0
      assert calls(:list_pickup_points) == 0
      assert query_count(queries) == 0

      assert Map.take(current_cart(view), [:shipping_method_uuid, :metadata, :updated_at]) ==
               Map.take(before, [:shipping_method_uuid, :metadata, :updated_at])

      # The counter counts: choosing a method reads and writes the cart.
      view |> element("#checkout-shipping-method-#{courier.uuid} input") |> render_click()
      assert query_count(queries) > 0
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

      # Away from the first tab and the default sort, so a reset would show.
      view |> element("#checkout-shipping-tab-courier") |> render_click()
      view |> element("#checkout-shipping-sort-cheapest") |> render_click()

      render_click(view, "shipping_tab", %{"tab" => "pickup_point"})
      render_click(view, "shipping_tab", %{})
      render_click(view, "shipping_sort", %{"sort" => "price"})
      render_click(view, "shipping_sort", %{"sort" => 1})

      assert has_element?(view, "#checkout-shipping-tab-courier[aria-pressed='true']")
      assert has_element?(view, "#checkout-shipping-sort-cheapest[aria-pressed='true']")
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
      trace_estimates(view)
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

    test "a row waiting for a retry after the carrier's rate limit is not final: nothing moves, no badge, until its retries are spent",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay)
      end)

      [a, b, c] = [method!(price: "5.00"), method!(price: "3.00"), method!(price: "1.00")]
      limited = c.uuid
      gate = gated(self())

      stub!(fn request, ctx ->
        if ctx.method.uuid == limited, do: {:error, :rate_limited}, else: gate.(request, ctx)
      end)

      {:ok, view} = to_shipping_step(conn)
      workers = waiting(2)
      view |> element("#checkout-shipping-sort-cheapest") |> render_click()

      for method <- [a, b], do: send(Map.fetch!(workers, method.uuid), :answer)
      settle(view)

      # The first answer and two retries: each time asked again, not final.
      for _retry <- 1..2 do
        assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]
        refute has_element?(view, "[id^='checkout-shipping-cheapest-']")
        assert has_element?(view, "#checkout-shipping-status", "Calculating delivery prices")
        fire_retry(view)
      end

      assert row_ids(view, "checkout") == [a.uuid, b.uuid, c.uuid]
      refute has_element?(view, "[id^='checkout-shipping-cheapest-']")

      # The third retry, limited too, is the last: the row is final.
      fire_retry(view)
      assert estimate_state(view).timer == nil
      assert row_ids(view, "checkout") == [b.uuid, a.uuid, c.uuid]
      assert has_element?(view, "#checkout-shipping-cheapest-#{b.uuid}")
      assert has_element?(view, "#checkout-shipping-status", "Delivery prices updated")
    end

    test "rows waiting for the window of the wave cap are not final: the order is kept until they are answered",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_waves,
        max: 1,
        per_ms: 60_000
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :shipping_estimate_waves) end)
      [a, b, c] = [method!(price: "0"), method!(price: "4.00"), method!(price: "3.00")]
      by_value = a.uuid

      # The first method costs a tenth of the declared value (2.50, then 5.00).
      stub!(fn request, ctx ->
        if ctx.method.uuid == by_value,
          do:
            {:ok, %Quote{amount: Decimal.div(request.declared_value, 10), currency: ctx.currency}},
          else: method_price(request, ctx)
      end)

      {:ok, view} = to_shipping_step(conn)
      settle(view)
      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "checkout") == [a.uuid, c.uuid, b.uuid]

      # A change of the cart: every row is capped, waiting for the window.
      [item] = current_cart(view).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      settle(view)

      assert has_element?(view, "#checkout-shipping-price-#{a.uuid}-calculated")
      assert row_ids(view, "checkout") == [a.uuid, c.uuid, b.uuid]
      refute has_element?(view, "[id^='checkout-shipping-cheapest-']")

      age_waves(view)
      fire_wave(view)

      assert has_element?(view, "#checkout-shipping-price-#{a.uuid}-estimate", "5.00")
      assert row_ids(view, "checkout") == [c.uuid, b.uuid, a.uuid]
      assert has_element?(view, "#checkout-shipping-cheapest-#{c.uuid}")
    end

    test "another sort chosen while a row waits orders the rows by it at once", %{conn: conn} do
      stub!(gated(self()))
      a = method!(price: "5.00", days: {1, 1})
      b = method!(price: "1.00", days: {5, 5})
      c = method!(price: "3.00", days: {3, 3})
      {:ok, view} = to_shipping_step(conn)
      trace_estimates(view)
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

    test "fastest: a time with only a lower bound is open-ended, after the bounded ones",
         %{conn: conn} do
      open = fixed_method!("2.00", days: {1, nil})
      bounded = fixed_method!("3.00", days: {4, 6})
      up_to = fixed_method!("4.00", days: {nil, 5})
      {:ok, view} = to_shipping_step(conn)

      assert has_element?(
               view,
               "#checkout-shipping-eta-#{open.uuid}",
               "Delivery in at least 1 day"
             )

      assert has_element?(view, "#checkout-shipping-eta-#{up_to.uuid}", "up to 5 days")

      view |> element("#checkout-shipping-sort-fastest") |> render_click()
      assert row_ids(view, "checkout") == [up_to.uuid, bounded.uuid, open.uuid]
    end

    test "a paid-on-delivery row has no amount: never Cheapest, after the priced rows",
         %{conn: conn} do
      cod = fixed_method!("0", pay_on_delivery: true)
      dear = fixed_method!("4.00")
      cheap = fixed_method!("3.00")
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      assert has_element?(view, "#checkout-shipping-price-#{cod.uuid}-pay-on-delivery")
      assert has_element?(view, "#checkout-shipping-cheapest-#{cheap.uuid}")
      refute has_element?(view, "#checkout-shipping-cheapest-#{cod.uuid}")

      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "checkout") == [cheap.uuid, dear.uuid, cod.uuid]
    end

    test "back from the review, the sort chosen stays", %{conn: conn} do
      [a, b] = [fixed_method!("5.00"), fixed_method!("1.00")]
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      view |> element("#checkout-shipping-method-#{a.uuid} input") |> render_click()
      view |> element("#checkout-shipping-sort-cheapest") |> render_click()
      assert row_ids(view, "checkout") == [b.uuid, a.uuid]

      render_click(view, "shipping_continue", %{})
      refute has_element?(view, "#checkout-shipping-step")
      render_click(view, "back_to_shipping", %{})
      settle(view)

      assert has_element?(view, "#checkout-shipping-step")
      assert has_element?(view, "#checkout-shipping-sort-cheapest[aria-pressed='true']")
      assert row_ids(view, "checkout") == [b.uuid, a.uuid]
      assert has_element?(view, "#checkout-shipping-method-#{a.uuid} input[checked]")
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
      assert LazyHTML.attribute(tab, "aria-pressed") == ["true"]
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

      assert has_element?(view, "#cart-shipping-tab-courier[aria-pressed='true']")
      assert has_element?(view, "#cart-shipping-status[aria-live='polite']")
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

      # The counter counts: choosing a method reads and writes the cart.
      view |> element("#cart-shipping-method-#{p2.uuid} input") |> render_click()
      assert query_count(queries) > 0
    end

    test "a method that can no longer be chosen says so, and keeps the selection", %{conn: conn} do
      _pickup = method!(price: "2.00")
      courier = method!(price: "6.00", service: "courier")
      conn = cart_session(conn, selected: courier, country: "US")
      {:ok, view, _html} = live(conn, "/cart")
      settle(view)
      refute has_element?(view, "#test-flash-error")

      stale = UUIDv7.generate()

      renders =
        for _click <- 1..2 do
          render_click(view, "select_shipping", %{"method_uuid" => stale})

          assert has_element?(view, "#test-flash-error", "Failed to set shipping method")
          assert checked_radios(view, "cart") == [courier.uuid]
          radio_renders(view, "cart")
        end

      assert [first, second] = renders
      assert first != second
      assert current_cart(view).shipping_method_uuid == courier.uuid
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
          "services" => Keyword.get(opts, :services),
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
        "pay_on_delivery" => Keyword.get(opts, :pay_on_delivery, false),
        "estimated_days_min" => min,
        "estimated_days_max" => max
      })

    method
  end

  # A guest whose cart holds one 25.00 physical product.
  defp cart_session(conn, opts) do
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

  # The JS commands of an element's `phx-click`.
  defp js_ops(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("phx-click")
    |> Enum.flat_map(&Jason.decode!/1)
  end

  # The render marks of every radio (`data-choice`): they change when the
  # radios are rendered anew.
  defp radio_renders(view, prefix) do
    marks =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{prefix}-shipping-method-list input[type='radio']")
      |> LazyHTML.attribute("data-choice")

    assert marks != [] and length(Enum.uniq(marks)) == 1
    marks
  end

  # The methods whose radio is checked, of every group.
  defp checked_radios(view, prefix) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{prefix}-shipping-method-list input[type='radio'][checked]")
    |> LazyHTML.attribute("value")
  end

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

  # The test is told of every message the page receives (`trace_estimates/1`),
  # so it can wait for one row's answer while the wave still asks the other
  # rows (`settle/1` would wait for them): the answer reached the page, and
  # `:sys.get_state/1` returns once the page has handled it.
  defp trace_estimates(view), do: :erlang.trace(view.pid, true, [:receive])

  defp await_estimate(view, method) do
    uuid = method.uuid

    assert_receive {:trace, _page, :receive, {:shipping_estimate, _wave, ^uuid, _key, _answer}},
                   5_000

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#checkout-shipping-price-#{uuid}-estimate")
  end

  defp estimate_state(view),
    do: :sys.get_state(view.pid).socket.assigns.shipping_estimate_state

  # Fires the page's pending wave timer by hand, then waits for the wave.
  defp fire_wave(view) do
    assert %{timer: {_timer, ref}} = estimate_state(view)
    send(view.pid, {:shipping_estimates_wave, ref})
    settle(view)
  end

  # A retry whose backoff is over: the limited rows' retry times moved back,
  # then the pending timer fired by hand.
  defp fire_retry(view) do
    :sys.replace_state(view.pid, fn %{socket: socket} = state ->
      aged =
        Map.new(socket.assigns.shipping_estimates, fn
          {uuid, %{retry_at: at} = entry} when is_integer(at) ->
            {uuid, %{entry | retry_at: at - 3_600_000}}

          other ->
            other
        end)

      %{state | socket: put_in(socket.assigns.shipping_estimates, aged)}
    end)

    fire_wave(view)
  end

  # Moves the page's waves a window back in time: the cap's window is free.
  defp age_waves(view) do
    :sys.replace_state(view.pid, fn %{socket: socket} = state ->
      waves = Enum.map(socket.assigns.shipping_estimate_state.waves, &(&1 - 60_001))
      %{state | socket: put_in(socket.assigns.shipping_estimate_state.waves, waves)}
    end)
  end

  # Back to the billing and on again: the shipping step lists the methods anew.
  defp relist(view) do
    render_click(view, "back_to_billing", %{})
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    settle(view)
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
