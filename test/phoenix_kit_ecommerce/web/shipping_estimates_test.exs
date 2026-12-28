defmodule PhoenixKitEcommerce.Web.ShippingEstimatesTest do
  @moduledoc """
  The estimates in the list of shipping methods: the checkout's shipping step
  and the cart page ask each row once per state of the cart, show a skeleton
  while asking, then the price; failures read as before, and nothing of it
  is charged.

  Providers are the `StubProvider` (registered through the application env,
  restored on exit), so this file does not run async.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  import ExUnit.CaptureLog

  require Logger

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitEcommerce, as: Shop

  alias PhoenixKitEcommerce.Shipping.{
    Cache,
    Destination,
    Locality,
    PickupPoint,
    Quote,
    RateLimit,
    Service
  }

  alias PhoenixKitEcommerce.Test.Repo
  alias PhoenixKitEcommerce.Test.Shipping.StubProvider
  alias PhoenixKitEcommerce.Web.ShippingEstimates

  @mismatch_event [:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]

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

    {:ok, _} =
      Billing.create_currency(%{code: "EUR", name: "Euro", symbol: "€", exchange_rate: "0.5"})

    PhoenixKit.Cache.clear(:billing_currencies)

    # No debounce unless a test sets one; no cap in the way.
    Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 0)

    on_exit(fn ->
      for key <- [
            :shipping_estimate_delay,
            :shipping_estimate_waves,
            :shipping_estimate_rate,
            :shipping_estimate_retry_delay
          ],
          do: Application.delete_env(:phoenix_kit_ecommerce, key)
    end)

    # Call counts below are real carrier calls: without the cache process
    # every quote reaches the stub (tests that start it ask distinct requests).
    assert Process.whereis(Cache) == nil

    position!("checkout")
    stub!(:country, &by_declared_value/2)
    :ok
  end

  # -- the checkout -----------------------------------------------------

  describe "the checkout's shipping step" do
    test "rows show a skeleton while asked, then the price", %{conn: conn} do
      stub!(:country, gated(self()))
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)

      for method <- [a, b] do
        assert has_element?(view, "#{cell(method)}[aria-busy='true']")
        assert has_element?(view, "#{cell(method)}-loading")
        refute has_element?(view, "#{cell(method)}-estimate")
      end

      # One live status beside the list, not the list nor its rows.
      assert has_element?(
               view,
               "#checkout-shipping-status[role='status'][aria-live='polite']",
               "Calculating delivery prices…"
             )

      refute has_element?(view, "#checkout-shipping-method-list[aria-live]")
      refute has_element?(view, "#checkout-shipping-method-list [aria-live]")

      release_all(2)
      settle(view)

      refute has_element?(view, "#checkout-shipping-status", "Calculating delivery prices…")

      for method <- [a, b] do
        refute has_element?(view, "#{cell(method)}-loading")
        refute has_element?(view, "#{cell(method)}[aria-busy]")
        # 25 base: a tenth of the declared value.
        assert has_element?(view, "#{cell(method)}-estimate", "2.50")
      end
    end

    test "a re-render or an unrelated event asks no carrier again", %{conn: conn} do
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
      assert quote_calls() == 1

      flush_services_calls()
      render(view)
      render_click(view, "no_such_event", %{})
      send(view.pid, :shipping_recheck)
      send(view.pid, {:currencies_changed, "USD"})
      settle(view)

      assert quote_calls() == 0
      assert services_calls() == 0
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "an unrelated event reads nothing for the estimates", %{conn: conn} do
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      {:ok, _cart} = Shop.set_cart_payment_option(current_cart(view), cod_option())
      settle(view)
      assert has_element?(view, "#{cell(a)}-estimate")

      ref = attach_payment_option_reads(view.pid)
      send(view.pid, :shipping_recheck)
      render_click(view, "no_such_event", %{})
      settle(view)

      assert payment_option_reads(ref) == 0
    end

    test "a change of the cart asks again in a new wave; the old wave is cancelled",
         %{conn: conn} do
      stub!(:country, gated(self()))
      a = method!()
      {:ok, view} = to_shipping_step(conn)

      assert_receive {:quote_waiting, first}, 5_000
      old_wave = wave_task(first, view)
      old_row = row_task(first, view)
      assert old_row != old_wave
      monitor = Process.monitor(old_wave)
      row_monitor = Process.monitor(old_row)

      # Two pieces: another request, asked again.
      [item] = current_cart(view).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      _ = :sys.get_state(view.pid)
      assert_receive {:quote_waiting, second}, 5_000

      assert_receive {:DOWN, ^monitor, :process, ^old_wave, {:shutdown, :superseded}}, 5_000
      # Its row task goes with it (the carrier call already made does not).
      assert_receive {:DOWN, ^row_monitor, :process, ^old_row, _reason}, 5_000
      assert wave_task(second, view) != old_wave
      assert has_element?(view, "#{cell(a)}-loading")

      send(second, :answer)
      settle(view)

      assert has_element?(view, "#{cell(a)}-estimate", "5.00")
    end

    test "an answer of a superseded wave is ignored", %{conn: conn} do
      stub!(:country, gated(self()))
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      assert_receive {:quote_waiting, worker}, 5_000
      %{key: key, answer: :loading} = estimates(view)[a.uuid]

      # The refusal of an older wave, still in the mailbox when this one asks.
      send(view.pid, {:shipping_estimate, make_ref(), a.uuid, key, {:error, :rate_limited}})
      _ = :sys.get_state(view.pid)
      assert %{answer: :loading, retries: 0} = estimates(view)[a.uuid]

      send(worker, :answer)
      settle(view)
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "an answer for a key the row no longer has is ignored", %{conn: conn} do
      stub!(:country, gated(self()))
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      assert_receive {:quote_waiting, worker}, 5_000
      %{wave: wave} = estimates(view)[a.uuid]

      late = {:ok, %Quote{amount: Decimal.new("1.00"), currency: "USD"}}
      send(view.pid, {:shipping_estimate, wave, a.uuid, :an_older_key, late})
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#{cell(a)}-loading")
      refute has_element?(view, "#{cell(a)}-estimate")

      send(worker, :answer)
      settle(view)
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "quick changes cost one wave, for the last state", %{conn: conn} do
      # The timer is fired by hand below, never by the clock.
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      assert quote_calls() == 0
      fire_wave(view)
      assert length(quote_requests(2)) == 2
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")

      [item] = current_cart(view).items

      for quantity <- 2..5 do
        {:ok, _cart} = Shop.update_cart_item(item, quantity)
        _ = :sys.get_state(view.pid)
      end

      # Waiting rows show the skeleton; nothing has been asked yet.
      assert has_element?(view, "#{cell(a)}-loading")
      assert quote_calls() == 0

      fire_wave(view)
      requests = quote_requests(2)

      # Each row once, for five pieces (a tenth of 125).
      assert Enum.all?(requests, &Decimal.equal?(&1.declared_value, "125"))
      assert quote_calls() == 0

      for method <- [a, b], do: assert(has_element?(view, "#{cell(method)}-estimate", "12.50"))
    end

    test "a page starts a bounded number of waves; past it rows wait for the window",
         %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_waves,
        max: 1,
        per_ms: 60_000
      )

      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
      flush_quote_calls()

      [item] = current_cart(view).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      settle(view)

      assert has_element?(view, "#{cell(a)}-calculated", "Calculated for your address")
      refute has_element?(view, "#{cell(a)}-estimate")
      assert quote_calls() == 0
      assert %{timer: {_timer, _ref}} = estimate_state(view)

      # The window frees (its clock moved on): the retry asks the row.
      age_waves(view)
      fire_wave(view)
      assert [_request] = quote_requests(1)
      assert has_element?(view, "#{cell(a)}-estimate", "5.00")
    end

    test "the retry of a capped row is stopped by a list without rows", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_waves, max: 1)
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      [item] = current_cart(view).items
      {:ok, _cart} = Shop.update_cart_item(item, 2)
      settle(view)
      assert has_element?(view, "#{cell(a)}-calculated")
      assert %{timer: {timer, _ref}} = estimate_state(view)

      # Back on billing, a change of the cart lists no methods.
      view |> element("button[phx-click='back_to_billing']") |> render_click()
      {:ok, _cart} = Shop.update_cart_item(item, 3)
      settle(view)

      assert estimate_state(view).timer == nil
      assert Process.read_timer(timer) == false
    end

    test "a stale wave timer is ignored", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      pending = estimate_state(view).timer

      send(view.pid, {:shipping_estimates_wave, make_ref()})
      settle(view)

      assert quote_calls() == 0
      assert has_element?(view, "#{cell(a)}-loading")
      assert estimate_state(view).timer == pending
    end

    test "a carrier over its estimate rate is asked again a few times, then shows no price",
         %{conn: conn} do
      start_supervised!(Cache)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      empty_estimate_bucket()
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      for method <- [a, b], do: assert(has_element?(view, "#{cell(method)}-calculated"))
      refute has_element?(view, "[id$='-unavailable']")
      assert quote_calls() == 0
      assert %{timer: {_timer, _ref}} = estimate_state(view)

      # Room in the bucket again: the retry prices the rows, the cart unchanged.
      RateLimit.reset()
      fire_retry(view)
      assert quote_calls() == 2
      for method <- [a, b], do: assert(has_element?(view, "#{cell(method)}-estimate", "2.50"))
    end

    test "a row limited past its retries stays without a price, asking no more",
         %{conn: conn} do
      start_supervised!(Cache)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      empty_estimate_bucket()
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      # The first answer and three retries, all limited.
      for _retry <- 1..3, do: fire_retry(view)

      assert estimate_state(view).timer == nil
      assert has_element?(view, "#{cell(a)}-calculated")
      assert length(estimate_state(view).waves) == 4
    end

    test "a retry counts against the page's waves", %{conn: conn} do
      start_supervised!(Cache)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_waves, max: 1)
      empty_estimate_bucket()
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      RateLimit.reset()
      fire_retry(view)

      # Capped, not asked: the one wave of the window is spent.
      assert length(estimate_state(view).waves) == 1
      assert quote_calls() == 0
      assert has_element?(view, "#{cell(a)}-calculated")
    end

    test "a limited row is not asked before its backoff is over, whatever wave comes first",
         %{conn: conn} do
      start_supervised!(Cache)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      empty_estimate_bucket()
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      assert %{answer: :limited, retries: 1} = estimates(view)[a.uuid]
      RateLimit.reset()

      # An earlier wave (a debounce, another row's retry) leaves it waiting,
      # with a timer for its own retry.
      fire_wave(view)
      assert quote_calls() == 0
      assert %{answer: :limited, retries: 1} = estimates(view)[a.uuid]
      assert %{timer: {timer, _ref}} = estimate_state(view)
      assert Process.read_timer(timer) > 50_000

      fire_retry(view)
      assert quote_calls() == 1
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "the selected row is not asked once its own quote is in effect", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      [a, _b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)

      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      settle(view)
      flush_quote_calls()

      fire_wave(view)
      assert quote_calls() == 1
    end

    test "leaving and re-entering the shipping step keeps the answers", %{conn: conn} do
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      settle(view)
      flush_quote_calls()

      for _toggle <- 1..25 do
        view |> element("#checkout-shipping-continue") |> render_click()
        view |> element("button[phx-click='back_to_shipping']", "") |> render_click()
        settle(view)
        assert has_element?(view, "#{cell(b)}-estimate", "2.50")
      end

      assert quote_calls() == 0
    end

    test "a misconfigured wave cap falls back to the defaults with one warning",
         %{conn: conn} do
      for bad <- [:bogus, %{max: 1}, [max: "1"], [max: 0, per_ms: 1], [unknown: 3]] do
        Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_waves, bad)
        a = method!()

        log =
          capture_log(fn ->
            {:ok, view} = to_shipping_step(conn)
            settle(view)
            [item] = current_cart(view).items
            {:ok, _cart} = Shop.update_cart_item(item, 2)
            settle(view)
            assert has_element?(view, "#{cell(a)}-estimate")
          end)

        assert length(String.split(log, "shipping_estimate_waves")) == 2, inspect(bad)
      end
    end

    test "a row the wave gave up on (its time ran out) shows no price", %{conn: conn} do
      stub!(:country, gated(self()))
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      assert_receive {:quote_waiting, worker}, 5_000

      %{key: key, wave: wave} = estimates(view)[a.uuid]
      ShippingEstimates.report_row({:exit, {{a.uuid, key, a, nil}, :timeout}}, view.pid, wave)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "#{cell(a)}-calculated")
      refute has_element?(view, "#{cell(a)}-loading")

      send(worker, :answer)
      settle(view)
      assert has_element?(view, "#{cell(a)}-calculated")
    end

    test "rows are asked at most four at a time, each answer shown as it comes",
         %{conn: conn} do
      stub!(:country, gated(self()))
      methods = for _ <- 1..6, do: method!()
      {:ok, view} = to_shipping_step(conn)
      bound = ShippingEstimates.max_concurrency()
      assert bound == 4

      waiting = for _ <- 1..bound, do: assert_receive({:quote_waiting, worker}, 5_000) && worker
      refute_receive {:quote_waiting, _}, 200

      # One answer: its row shows it while others still wait, and one more is asked.
      [first | rest] = waiting
      send(first, :answer)
      assert_receive {:quote_waiting, fifth}, 5_000
      refute_receive {:quote_waiting, _}, 200
      _ = :sys.get_state(view.pid)

      shown = Enum.count(methods, &has_element?(view, "#{cell(&1)}-estimate"))
      assert shown == 1

      for worker <- rest ++ [fifth], do: send(worker, :answer)
      release_all(1)
      settle(view)

      for method <- methods, do: assert(has_element?(view, "#{cell(method)}-estimate", "2.50"))
    end

    test "a wave that ends without a row's answer leaves no skeleton behind" do
      cart = Shop.get_cart!(cart_session(build_conn()) && Process.get(:cart_uuid))
      a = method!()
      entry = %{key: :k, method: a, request: nil, answer: :loading, reported?: false}

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, cart: cart, shipping_estimates: %{a.uuid => entry}}
      }

      for result <- [{:exit, :boom}, {:ok, :ok}] do
        assert ShippingEstimates.handle_async(result, socket).assigns.shipping_estimate_rows ==
                 %{a.uuid => :none}
      end
    end

    test "a row whose ask crashes shows no price, the page lives on", %{conn: conn} do
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)

      # Before the wave: a row the shop's own code cannot ask.
      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        %{
          state
          | socket: put_in(socket.assigns.shipping_estimates[a.uuid].method, %{uuid: a.uuid})
        }
      end)

      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log([level: :debug], fn ->
          fire_wave(view)
          assert [_request] = quote_requests(1)
        end)

      assert has_element?(view, "#{cell(a)}-calculated", "Calculated for your address")
      assert has_element?(view, "#{cell(b)}-estimate", "2.50")
      # A bug of the shop's own code is told apart from a carrier's "no price".
      assert log =~ "Shipping estimate of method #{a.uuid} raised"
      assert log =~ "FunctionClauseError"
    end

    test "a method that leaves the list while asked does not crash the page", %{conn: conn} do
      stub!(:country, gated(self()))
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      workers = for _ <- 1..2, do: assert_receive({:quote_waiting, worker}, 5_000) && worker

      # The shop removes one; the shopper goes back and forth.
      {:ok, _} = Shop.update_shipping_method(a, %{active: false})
      view |> element("button[phx-click='back_to_billing']") |> render_click()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      refute has_element?(view, cell(a))

      # Every answer arrives, the removed method's included.
      for worker <- workers, do: send(worker, :answer)
      release_pending()
      settle(view)

      assert has_element?(view, "#{cell(b)}-estimate", "2.50")
      refute has_element?(view, cell(a))
    end

    test "a list without rows stops the wave in flight", %{conn: conn} do
      stub!(:country, gated(self()))
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      assert_receive {:quote_waiting, worker}, 5_000
      wave = wave_task(worker, view)
      monitor = Process.monitor(wave)

      {:ok, _} = Shop.update_shipping_method(a, %{active: false})
      view |> element("button[phx-click='back_to_billing']") |> render_click()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      assert_receive {:DOWN, ^monitor, :process, ^wave, {:shutdown, :cancel}}, 5_000
      settle(view)
      refute has_element?(view, cell(a))
    end

    test "a cart that arrives in another currency is shown in it without asking",
         %{conn: conn} do
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      assert has_element?(view, "#{cell(a)}-estimate", "$2.50")
      flush_quote_calls()

      {:ok, eur} = Shop.redenominate_cart(current_cart(view), "EUR")
      assert eur.currency == "EUR"
      settle(view)

      assert has_element?(view, "#{cell(a)}-estimate", "€1.25")
      assert quote_calls() == 0
    end

    test "a carrier failure reads as before, a business error as unavailable", %{conn: conn} do
      offline = method!()
      crashing = method!(service: "courier")
      refused = method!(service: "locker")

      stub!(:country, fn request, ctx ->
        case request.service do
          "branch" -> {:error, :offline}
          "courier" -> raise "boom"
          "locker" -> {:error, :too_heavy}
          _ -> by_declared_value(request, ctx)
        end
      end)

      log =
        capture_log(fn ->
          {:ok, view} = to_shipping_step(conn)
          settle(view)

          assert has_element?(view, "#{cell(offline)}-calculated", "Calculated for your address")
          assert has_element?(view, "#{cell(crashing)}-calculated", "Calculated for your address")
          assert has_element?(view, "#{cell(refused)}-unavailable", "Not available")

          for method <- [offline, crashing, refused] do
            refute has_element?(view, "#{cell(method)}-estimate")
            # The method's own 7.00 is never shown as the carrier's.
            refute has_element?(view, cell(method), "7.00")
          end
        end)

      refute log =~ ":too_heavy"
    end

    test "rows that need no carrier ask none", %{conn: conn} do
      free = method!(free_above: "10")
      on_delivery = method!(pay_on_delivery: true)
      fixed = fixed_method!()
      unscoped = method!(service: "door")

      {:ok, view} = to_shipping_step(conn)
      settle(view)

      assert quote_calls() == 0
      assert has_element?(view, "#{cell(free)}-free")
      assert has_element?(view, "#{cell(on_delivery)}-pay-on-delivery")
      assert has_element?(view, "#{cell(fixed)}-amount", "4.00")
      assert has_element?(view, "#{cell(unscoped)}-calculated")
    end

    test "the selected row shows its estimate until its own quote, which is what is charged",
         %{conn: conn} do
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)

      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      settle(view)

      cart = current_cart(view)
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
      assert has_element?(view, "#checkout-shipping-continue[disabled]")
      assert Shop.shipping_quote_blocks_checkout?(cart)
      # Selecting it asked nothing new: the request is the same.
      assert quote_calls() == 1

      bind!(cart)
      settle(view)

      assert has_element?(view, "#{cell(a)}-amount", "2.50")
      refute has_element?(view, "#{cell(a)}-estimate")
      refute has_element?(view, "#checkout-shipping-continue[disabled]")
      assert Decimal.equal?(current_cart(view).shipping_amount, "2.50")
    end

    test "a selected row bound in fallback or unavailable shows what it showed before",
         %{conn: conn} do
      for {answer, shown} <- [
            {{:error, :offline}, {"-amount", "7.00"}},
            {{:error, :too_heavy}, {"-unavailable", "Not available"}}
          ] do
        stub!(:country, fn request, ctx ->
          if request.destination.pickup_point,
            do: answer,
            else: by_declared_value(request, ctx)
        end)

        a = method!()

        capture_log(fn ->
          {:ok, view} = to_shipping_step(conn)
          settle(view)

          view
          |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']")
          |> render_click()

          settle(view)

          {:ok, cart} =
            Shop.set_cart_shipping_destination(current_cart(view), point())

          {:ok, _cart} = Shop.quote_cart_shipping(cart)
          settle(view)

          {suffix, text} = shown
          assert has_element?(view, "#{cell(a)}#{suffix}", text)
          refute has_element?(view, "#{cell(a)}-estimate")
        end)
      end
    end

    test "a quote that differs from the estimate is reported once", %{conn: conn} do
      ref = attach_mismatch()

      stub!(:country, fn request, ctx ->
        if request.destination.pickup_point,
          do: {:ok, %Quote{amount: Decimal.new("9.00"), currency: ctx.currency}},
          else: by_declared_value(request, ctx)
      end)

      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      settle(view)

      log =
        capture_log(fn ->
          bind!(current_cart(view))
          settle(view)
          send(view.pid, :shipping_recheck)
          settle(view)
        end)

      uuid = a.uuid

      assert_received {^ref, %{count: 1},
                       %{
                         method_uuid: ^uuid,
                         provider: "stub",
                         estimate_amount: estimate,
                         quote_amount: bound,
                         estimate_currency: "USD",
                         quote_currency: "USD"
                       }}

      assert Decimal.equal?(estimate, "2.5") and Decimal.equal?(bound, "9.00")
      refute_received {^ref, _, _}
      assert log =~ "rate_scope"
      # The buyer sees, and pays, the quote.
      assert has_element?(view, "#{cell(a)}-amount", "9.00")
    end

    test "the warning is logged once a while per method and service, the event every time" do
      start_supervised!(Cache)
      ref = attach_mismatch()

      stub!(:country, fn request, ctx ->
        if request.destination.pickup_point,
          do: {:ok, %Quote{amount: Decimal.new("9.00"), currency: ctx.currency}},
          else: by_declared_value(request, ctx)
      end)

      a = method!()

      log =
        capture_log(fn ->
          for _page <- 1..2 do
            {:ok, view} = to_shipping_step(build_conn())
            settle(view)

            view
            |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']")
            |> render_click()

            settle(view)
            bind!(current_cart(view))
            settle(view)
          end
        end)

      assert_received {^ref, _, _}
      assert_received {^ref, _, _}
      assert length(String.split(log, "rate_scope")) == 2
    end

    test "a quote equal to the estimate is not reported", %{conn: conn} do
      ref = attach_mismatch()
      a = method!()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      settle(view)

      bind!(current_cart(view))
      settle(view)

      refute_received {^ref, _, _}
    end
  end

  describe "the selected row's own quote" do
    test "a row bound while still queued is asked once it is no longer bound", %{conn: conn} do
      # The timer is fired by hand below, never by the clock.
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      assert %{answer: :queued} = estimates(view)[a.uuid]

      # Its own quote comes into effect inside the debounce: no wave asks it,
      # so it does not wait for one.
      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      settle(view)
      refute Map.has_key?(estimates(view), a.uuid)
      fire_wave(view)
      assert estimate_calls() == 1

      # Another method chosen: the row is no longer bound and is asked.
      view |> element("#checkout-shipping-method-#{b.uuid} input[type='radio']") |> render_click()
      settle(view)
      assert has_element?(view, "#{cell(a)}-loading")

      fire_wave(view)
      assert estimate_calls() == 1
      refute has_element?(view, "#{cell(a)}-loading")
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "a row being asked when its own quote comes into effect keeps its answer, compared with the quote",
         %{conn: conn} do
      ref = attach_mismatch()
      test = self()

      stub!(:country, fn request, ctx ->
        if request.destination.pickup_point,
          do: {:ok, %Quote{amount: Decimal.new("9.00"), currency: ctx.currency}},
          else: gated(test).(request, ctx)
      end)

      a = method!()
      {:ok, view} = to_shipping_step(conn)
      assert_receive {:quote_waiting, worker}, 5_000

      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      # Not `settle/1`: it would wait for the wave the test holds.
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#{cell(a)}-amount")
      assert %{answer: :loading} = estimates(view)[a.uuid]

      log =
        capture_log(fn ->
          send(worker, :answer)
          settle(view)
        end)

      assert {:ok, %Quote{}} = estimates(view)[a.uuid].answer
      assert_received {^ref, %{count: 1}, %{estimate_amount: _, quote_amount: _}}
      assert log =~ "rate_scope"
      assert has_element?(view, "#{cell(a)}-amount", "9.00")
    end

    test "a row being asked when its own quote comes into effect, then refused by the rate limit, is asked once no longer bound",
         %{conn: conn} do
      # No retry by the clock: a retry would have to come from a timer.
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      test = self()
      # Held while set: the first wave's estimates wait for the test.
      hold = :counters.new(1, [])
      :counters.put(hold, 1, 1)

      stub!(:country, fn request, ctx ->
        cond do
          request.destination.pickup_point -> by_declared_value(request, ctx)
          :counters.get(hold, 1) == 1 -> gated(test).(request, ctx)
          true -> by_declared_value(request, ctx)
        end
      end)

      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      workers = for _ <- 1..2, do: assert_receive({:quote_waiting, worker}, 5_000) && worker

      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      # Not `settle/1`: it would wait for the wave the test holds.
      _ = :sys.get_state(view.pid)
      assert %{answer: :loading, key: key, wave: wave} = estimates(view)[a.uuid]

      # The carrier's rate limit refuses it while it is bound: no wave asks a
      # bound row, so it is not left waiting for a retry.
      send(view.pid, {:shipping_estimate, wave, a.uuid, key, {:error, :rate_limited}})
      _ = :sys.get_state(view.pid)
      refute Map.has_key?(estimates(view), a.uuid)

      :counters.put(hold, 1, 0)
      for worker <- workers, do: send(worker, :answer)
      settle(view)
      assert has_element?(view, "#{cell(b)}-estimate", "2.50")
      flush_quote_calls()

      # Another method chosen: the row is no longer bound, a wave asks it and
      # it is final.
      view |> element("#checkout-shipping-method-#{b.uuid} input[type='radio']") |> render_click()
      settle(view)
      settle(view)

      assert estimate_calls() == 1
      assert {:ok, _estimate} = estimates(view)[a.uuid].answer
      assert has_element?(view, "#{cell(a)}-estimate", "2.50")
    end

    test "a wave that stops the one asking the bound row drops that row", %{conn: conn} do
      test = self()

      stub!(:country, fn request, ctx ->
        if request.destination.pickup_point,
          do: by_declared_value(request, ctx),
          else: gated(test).(request, ctx)
      end)

      [a, b] = [method!(), method!()]
      {:ok, view} = to_shipping_step(conn)
      first = for _ <- 1..2, do: assert_receive({:quote_waiting, worker}, 5_000) && worker

      view |> element("#checkout-shipping-method-#{a.uuid} input[type='radio']") |> render_click()
      bind!(current_cart(view))
      # Not `settle/1`: it would wait for the wave the test holds.
      _ = :sys.get_state(view.pid)
      assert has_element?(view, "#{cell(a)}-amount")
      assert %{answer: :loading} = estimates(view)[a.uuid]

      # The other row waits for a new wave, which stops the one in flight.
      ref = make_ref()

      :sys.replace_state(view.pid, fn %{socket: socket} = state ->
        socket = put_in(socket.assigns.shipping_estimates[b.uuid].answer, :queued)
        %{state | socket: put_in(socket.assigns.shipping_estimate_state.timer, {nil, ref})}
      end)

      send(view.pid, {:shipping_estimates_wave, ref})
      assert_receive {:quote_waiting, second}, 5_000

      # The bound row's request died with the old wave: it waits for nothing.
      refute Map.has_key?(estimates(view), a.uuid)

      for worker <- [second | first], do: send(worker, :answer)
      settle(view)
      assert has_element?(view, "#{cell(b)}-estimate", "2.50")
      assert has_element?(view, "#{cell(a)}-amount", "2.50")
    end

    test "a row still queued when its quote comes into effect is not pending; the quote going stale asks it afresh",
         %{conn: conn} do
      # The timer is fired by hand below, never by the clock.
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_delay, 60_000)
      {a, b} = priced_pair()
      {:ok, view} = to_shipping_step(conn)
      assert has_element?(view, "#{cell(a)}-loading")
      assert ShippingEstimates.pending?(estimates(view), a.uuid)

      bind_selected!(view, a)
      settled_with_badge!(view, a, b)

      # The stored quote ages out, the request unchanged: the row is asked
      # afresh, once (the picker may ask its own quote again: not counted).
      stale = current_cart(view)
      metadata = put_in(stale.metadata, ["shipping_quote", "fetched_at"], "2020-01-01T00:00:00Z")
      stale = stale |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
      send(view.pid, {:shipping_selected, stale})
      _ = :sys.get_state(view.pid)
      flush_quote_calls()

      # Loading, unless the picker's fresh quote is in already.
      assert has_element?(view, "#{cell(a)}-loading") or has_element?(view, cell(a), "2.50")
      fire_wave(view)
      # At most once: the picker asks its own quote for the stale one too, and
      # when that is stored before the wave fires, the row has its price and
      # is not asked at all.
      assert estimate_calls() <= 1
      refute ShippingEstimates.pending?(estimates(view), a.uuid)
      # The estimate, or the picker's fresh quote if it came back first.
      assert has_element?(view, cell(a), "2.50")
    end

    test "a row limited when its quote comes into effect is not pending", %{conn: conn} do
      start_supervised!(Cache)
      Application.put_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay, 60_000)
      {a, b} = priced_pair()
      empty_estimate_bucket()
      {:ok, view} = to_shipping_step(conn)
      settle(view)
      assert %{answer: :limited} = estimates(view)[a.uuid]

      # A binding quote is never limited by the estimate bucket.
      bind_selected!(view, a)
      RateLimit.reset()
      age_retries(view)
      settled_with_badge!(view, a, b)
    end
  end

  describe "pending?/2" do
    test "true while an answer is still to come, false once it is final" do
      for answer <- [:queued, :loading, :capped, :limited] do
        assert ShippingEstimates.pending?(%{"m" => %{answer: answer, retries: 0}}, "m"),
               inspect(answer)
      end

      final = [:failed, {:ok, %Quote{amount: Decimal.new("1")}}, {:error, :rate_limited}]

      for answer <- final do
        refute ShippingEstimates.pending?(%{"m" => %{answer: answer, retries: 3}}, "m"),
               inspect(answer)
      end

      refute ShippingEstimates.pending?(%{}, "m")
    end
  end

  # -- the cart page ----------------------------------------------------

  describe "the cart page" do
    test "the dead render asks nothing, the connected page asks each row once", %{conn: conn} do
      position!("cart")
      a = method!()
      b = method!()
      conn = cart_session(conn, selected: a, country: "US")

      html = conn |> get("/cart") |> html_response(200)
      assert html =~ "cart-shipping-price-#{b.uuid}-calculated"
      refute html =~ "cart-shipping-price-#{b.uuid}-loading"
      assert quote_calls() == 0

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-shipping-price-#{a.uuid}-estimate", "2.50")
      assert has_element?(view, "#cart-shipping-price-#{b.uuid}-estimate", "2.50")
      assert quote_calls() == 2
      # One live status beside the list; the picker of the selected method
      # (inside the list) is not in a live region.
      assert has_element?(view, "#cart-shipping-status[role='status'][aria-live='polite']")
      assert has_element?(view, "#cart-shipping-method-list #shipping-picker-#{a.uuid}")
      refute has_element?(view, "#cart-shipping-method-list[aria-live]")
      refute has_element?(view, "#cart-shipping-method-list [aria-live]")
    end

    test "the selected row with its own current quote is not asked", %{conn: conn} do
      position!("cart")
      a = method!()
      b = method!()
      conn = cart_session(conn, selected: a, country: "US")
      bind!(Shop.get_cart!(Process.get(:cart_uuid)))
      flush_quote_calls()

      {:ok, view, _html} = live(conn, "/cart")
      settle(view)

      assert has_element?(view, "#cart-shipping-price-#{a.uuid}-amount", "2.50")
      assert has_element?(view, "#cart-shipping-price-#{b.uuid}-estimate", "2.50")
      assert quote_calls() == 1
    end
  end

  # -- helpers ----------------------------------------------------------

  defp cell(method), do: "#checkout-shipping-price-#{method.uuid}"

  defp position!(value) do
    PhoenixKit.Settings.update_setting_with_module(
      "shop_shipping_selection_position",
      value,
      "shop"
    )
  end

  # The quote is a tenth of the declared value, so a change of the cart shows.
  defp by_declared_value(request, ctx) do
    {:ok,
     %Quote{
       amount: request.declared_value |> Decimal.div(10) |> Decimal.round(2),
       currency: ctx.currency
     }}
  end

  # Answers when the test says so.
  defp gated(test) do
    fn request, ctx ->
      send(test, {:quote_waiting, self()})

      receive do
        :answer -> by_declared_value(request, ctx)
      end
    end
  end

  defp callers(pid) do
    {:dictionary, dictionary} = Process.info(pid, :dictionary)
    Keyword.fetch!(dictionary, :"$callers")
  end

  # The page's wave task a provider call runs under: the caller right below
  # the LiveView.
  defp wave_task(worker, view) do
    callers = callers(worker)
    index = Enum.find_index(callers, &(&1 == view.pid))
    assert index && index > 0
    Enum.at(callers, index - 1)
  end

  # The wave's row task a provider call runs under: the caller right below
  # the wave task.
  defp row_task(worker, view) do
    callers = callers(worker)
    index = Enum.find_index(callers, &(&1 == view.pid))
    assert index && index > 1
    Enum.at(callers, index - 2)
  end

  # The carrier calls for an estimate: one of the country carries no
  # destination, a binding quote does.
  defp estimate_calls(count \\ 0) do
    receive do
      {:stub_called, :quote, [request]} ->
        estimate_calls(if(request.destination == %Destination{}, do: count + 1, else: count))
    after
      0 -> count
    end
  end

  defp estimates(view), do: :sys.get_state(view.pid).socket.assigns.shipping_estimates

  # Two methods of one kind: the first priced by the declared value (2.50),
  # the second at 9.00.
  defp priced_pair do
    [a, b] = [method!(), method!()]
    dear = b.uuid

    stub!(:country, fn request, ctx ->
      if ctx.method.uuid == dear,
        do: {:ok, %Quote{amount: Decimal.new("9.00"), currency: ctx.currency}},
        else: by_declared_value(request, ctx)
    end)

    {a, b}
  end

  # Selects the method and binds its own quote; no estimate is asked.
  defp bind_selected!(view, method) do
    view
    |> element("#checkout-shipping-method-#{method.uuid} input[type='radio']")
    |> render_click()

    bind!(current_cart(view))
    settle(view)
    assert estimate_calls() == 0
  end

  # The bound row is not pending; the next wave asks only the other row; the
  # group settles: the badge and the status line show.
  defp settled_with_badge!(view, bound, other) do
    refute ShippingEstimates.pending?(estimates(view), bound.uuid)
    fire_wave(view)
    assert estimate_calls() == 1

    assert has_element?(view, "#{cell(bound)}-amount", "2.50")
    assert has_element?(view, "#{cell(other)}-estimate", "9.00")
    assert has_element?(view, "#checkout-shipping-cheapest-#{bound.uuid}")
    assert has_element?(view, "#checkout-shipping-status", "Delivery prices updated.")
  end

  # Moves the retry times of the page's limited rows back: their backoff is over.
  defp age_retries(view) do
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
  end

  # A retry whose backoff is over: the pending timer, fired by hand.
  defp fire_retry(view) do
    age_retries(view)
    fire_wave(view)
  end

  defp estimate_state(view),
    do: :sys.get_state(view.pid).socket.assigns.shipping_estimate_state

  # Fires the page's pending wave timer by hand, then waits for the wave.
  defp fire_wave(view) do
    assert %{timer: {_timer, ref}} = estimate_state(view)
    send(view.pid, {:shipping_estimates_wave, ref})
    settle(view)
  end

  # Moves the page's waves a window back in time: the cap's window is free.
  defp age_waves(view) do
    :sys.replace_state(view.pid, fn %{socket: socket} = state ->
      waves = Enum.map(socket.assigns.shipping_estimate_state.waves, &(&1 - 60_001))
      %{state | socket: put_in(socket.assigns.shipping_estimate_state.waves, waves)}
    end)
  end

  # No estimate of the stub gets a token until `RateLimit.reset/0`.
  defp empty_estimate_bucket do
    :ets.insert(
      :phoenix_kit_ecommerce_shipping_rate_limit,
      {{"stub", :estimate}, 0, System.monotonic_time(:millisecond) + 3_600_000}
    )
  end

  defp point do
    %Destination{
      locality: %Locality{id: "L1", name: "Springfield"},
      pickup_point: %PickupPoint{id: "P1", name: "Branch 1"}
    }
  end

  # Answers every call that waits now or within a moment.
  defp release_pending do
    receive do
      {:quote_waiting, worker} ->
        send(worker, :answer)
        release_pending()
    after
      300 -> :ok
    end
  end

  defp release_all(count) do
    for _ <- 1..count do
      assert_receive {:quote_waiting, worker}, 5_000
      send(worker, :answer)
    end
  end

  defp services(scope) do
    [
      %Service{key: "branch", label: "Branch", destination: :pickup_point, rate_scope: scope},
      %Service{key: "courier", label: "Courier", destination: :address, rate_scope: scope},
      %Service{key: "locker", label: "Locker", destination: :pickup_point, rate_scope: scope},
      %Service{key: "door", label: "Door", destination: :address}
    ]
  end

  defp stub!(scope, quote) do
    flush_quote_calls()
    StubProvider.put(%{services: services(scope), quote: quote, notify: self()})
  end

  defp cod_option do
    case Billing.get_payment_option_by_code("cod") do
      nil ->
        {:ok, option} =
          Billing.create_payment_option(%{
            "name" => "cod",
            "code" => "cod",
            "type" => "offline",
            "active" => true
          })

        option

      option ->
        option
    end
  end

  # Reads of the payment options table by the page (the cash-on-delivery
  # check of an estimate's request).
  defp attach_payment_option_reads(page) do
    ref = make_ref()
    test_pid = self()
    handler = "payment-option-reads-#{inspect(ref)}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == page and metadata.source == "phoenix_kit_payment_options",
          do: send(test_pid, {ref, :read})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  defp payment_option_reads(ref, count \\ 0) do
    receive do
      {^ref, :read} -> payment_option_reads(ref, count + 1)
    after
      0 -> count
    end
  end

  defp attach_mismatch do
    ref = make_ref()
    test_pid = self()
    handler = "estimate-mismatch-#{inspect(ref)}"

    :telemetry.attach(
      handler,
      @mismatch_event,
      fn _event, measurements, metadata, _config ->
        send(test_pid, {ref, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  # The cart's own quote, for a pickup point: as the picker stores it.
  defp bind!(cart) do
    {:ok, cart} = Shop.set_cart_shipping_destination(cart, point())
    {:ok, cart} = Shop.quote_cart_shipping(cart)
    assert Shop.shipping_quote_status(cart) == :ok
    cart
  end

  defp method!(opts \\ []) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Carrier #{System.unique_integer([:positive])}",
        "price" => "7.00",
        "free_above_amount" => Keyword.get(opts, :free_above),
        "pay_on_delivery" => Keyword.get(opts, :pay_on_delivery, false),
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

  defp fixed_method! do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Fixed #{System.unique_integer([:positive])}",
        "price" => "4.00",
        "active" => true
      })

    method
  end

  # A guest whose cart holds one 25.00 physical product.
  defp cart_session(conn, opts \\ []) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Estimate Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    session_id = "estimates-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    if method = opts[:selected] do
      {:ok, _cart} = Shop.set_cart_shipping(cart, method, opts[:country])
    end

    Process.put(:cart_uuid, cart.uuid)
    Plug.Test.init_test_session(conn, %{"shop_session_id" => session_id})
  end

  # Billing filled in for the US: the shipping step lists the methods.
  defp to_shipping_step(conn) do
    {:ok, view, _html} = live(cart_session(conn), "/checkout")
    view |> fill_billing_form(country: "US") |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    assert has_element?(view, "#checkout-shipping-step")
    {:ok, view}
  end

  defp current_cart(_view), do: Shop.get_cart!(Process.get(:cart_uuid))

  defp settle(view) do
    for _round <- 1..2 do
      _ = :sys.get_state(view.pid)
      render_async(view, 5_000)
    end

    :ok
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

  # The requests of the next `count` quote calls, waiting for them.
  defp quote_requests(count) do
    for _ <- 1..count do
      assert_receive {:stub_called, :quote, [request]}, 5_000
      request
    end
  end

  defp services_calls(count \\ 0) do
    receive do
      {:stub_called, :services, _args} -> services_calls(count + 1)
    after
      0 -> count
    end
  end

  defp flush_services_calls do
    services_calls()
    :ok
  end
end
