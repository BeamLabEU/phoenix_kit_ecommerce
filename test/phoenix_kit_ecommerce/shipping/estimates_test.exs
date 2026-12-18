defmodule PhoenixKitEcommerce.Shipping.EstimatesTest do
  @moduledoc """
  Estimates: the prices of the shipping list before the shopper has given a
  method a place (`Shop.shipping_estimate_requests/3`,
  `Shop.request_shipping_estimate/3`, `Shop.present_shipping_estimate/3`). What is asked, of whom, how
  the answer is priced (exactly like the cart's own quote) and that nothing
  of it reaches the cart.
  """

  # Changes the application env (provider registry) and the currency table.
  use PhoenixKitEcommerce.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitEcommerce, as: Shop

  alias PhoenixKitEcommerce.Shipping.{
    Cache,
    Destination,
    Locality,
    PickupPoint,
    Quote,
    RateRequest,
    Service
  }

  alias PhoenixKitEcommerce.Test.Shipping.StubProvider

  @locality %Locality{id: "L1", name: "Kyiv"}

  defmodule OtherProvider do
    @moduledoc false
    @behaviour PhoenixKitEcommerce.Shipping.Provider

    alias PhoenixKitEcommerce.Shipping.{Quote, Service}

    @impl true
    def key, do: "other"
    @impl true
    def label, do: "Other"

    @impl true
    def services(_ctx) do
      [
        %Service{
          key: "locker",
          label: "Locker",
          destination: :pickup_point,
          rate_scope: :country
        },
        %Service{key: "door", label: "Door", destination: :address, rate_scope: :locality}
      ]
    end

    @impl true
    def settings_fields, do: []

    @impl true
    def quote(request, ctx) do
      send(List.first(Process.get(:"$callers", [])) || self(), {:other_quote, request})
      {:ok, %Quote{amount: Decimal.new(3), currency: ctx.currency}}
    end
  end

  setup do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)

    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [
      StubProvider,
      OtherProvider
    ])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)
    end)

    stub!(:country, quote_with("4.35"))
    :ok
  end

  # -- the same amount through both paths -----------------------------

  describe "an estimate is priced like the cart's own quote" do
    for {label, pricing} <- [
          {"a markup percentage", [markup: "10"]},
          {"a fixed markup", [markup: "0", markup_fixed: "2.50"]},
          {"both markups and a rounding step",
           [markup: "7.5", markup_fixed: "1", round_to: "0.5"]},
          {"no markup, rounded to whole units", [markup: "0", round_to: "1"]}
        ] do
      test "with #{label}" do
        cart = selected_cart!(method!(unquote(pricing)))
        assert_same_amount(cart)
      end
    end

    test "below the free-shipping threshold" do
      cart = selected_cart!(method!(markup: "10", free_above: "1000"))
      bound = assert_same_amount(cart)
      refute Decimal.equal?(bound.shipping_amount, 0)
    end

    test "above the free-shipping threshold the row is free and the carrier is not asked" do
      method = method!(markup: "10", free_above: "10")
      cart = selected_cart!(method)

      assert estimates(cart, [method]) == %{method.uuid => :none}
      refute_received {:stub_called, :quote, _}

      # Priced all the same, the estimate path gives the 0 the cart pays.
      bound = bind!(cart)
      assert amount?(bound.shipping_amount, "0")

      assert {:ok, %{price: price, quote_status: :estimate}} =
               Shop.present_shipping_estimate(cart, method, {:ok, a_quote("4.35")})

      assert amount?(price, "0")
      assert Decimal.equal?(Shop.present_shipping_method(bound, method).price, price)
    end

    test "with cash on delivery: the same COD amount is asked, the same fee shown" do
      test_pid = self()

      stub!(:country, fn request, ctx ->
        send(test_pid, {:request, request})

        {:ok,
         %Quote{amount: Decimal.new("4.35"), cod_fee: Decimal.new("1.20"), currency: ctx.currency}}
      end)

      method = method!(markup: "10")
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_payment_option(cart, ensure_payment_option("cod"))

      assert {:ok, estimate} = estimates(cart, [method])[method.uuid]

      assert_received {:request, %RateRequest{cod_amount: estimate_cod}}

      bound = bind!(cart)
      assert_received {:request, %RateRequest{cod_amount: binding_cod}}

      assert amount?(estimate_cod, "25") and Decimal.equal?(estimate_cod, binding_cod)
      presented = Shop.present_shipping_method(bound, method)
      assert Decimal.equal?(estimate.price, presented.price)
      assert Decimal.equal?(estimate.estimate.cod_fee, presented.estimate.cod_fee)
    end

    test "a quote in the base currency on a cart in another currency" do
      with_eur_cart(fn ->
        cart = selected_cart!(method!(markup: "10"), price: "110.00")
        assert cart.currency == "EUR" and cart.base_currency == "USD"
        stub!(:country, quote_with("100", "USD"))

        bound = assert_same_amount(cart)
        # 100 USD + 10% = 110 USD = 100.00 EUR
        assert amount?(bound.shipping_amount, "100")
      end)
    end

    test "a quote in the cart's own currency" do
      with_eur_cart(fn ->
        cart = selected_cart!(method!(markup: "10"), price: "110.00")
        stub!(:country, quote_with("50", "EUR"))

        bound = assert_same_amount(cart)
        assert amount?(bound.shipping_amount, "55")
      end)
    end

    test "a quote in a currency the cart cannot use is no estimate, never the method's price" do
      with_eur_cart(fn ->
        method = method!(markup: "10")
        cart = selected_cart!(method, price: "110.00")
        stub!(:country, quote_with("50", "GBP"))

        assert estimates(cart, [method]) == %{method.uuid => :none}

        # The cart's own quote falls back to the method's price; the estimate does not.
        assert Shop.shipping_quote_status(bind!(cart)) == :fallback
      end)
    end

    test "a quote the cart's own currencies cannot take is no estimate" do
      with_eur_cart(fn ->
        method = method!(markup: "10")
        cart = selected_cart!(method, price: "110.00")

        # A cart that does not record its base currency: the shop's base (USD)
        # passes the classification, but the amount cannot be put in EUR.
        unrecorded = %{cart | base_currency: nil}
        answer = {:ok, a_quote("50", "USD")}

        assert Shop.present_shipping_estimate(unrecorded, method, answer) == :none
        assert {:ok, _} = Shop.present_shipping_estimate(cart, method, answer)
      end)
    end
  end

  # -- who is asked, with what ----------------------------------------

  describe "the request" do
    test "a service that declares no scope is never asked" do
      stub!(nil, quote_with("4.35"))
      method = method!()
      cart = selected_cart!(method)

      assert estimates(cart, [method]) == %{method.uuid => :none}
      assert {%{}, _scopes} = Shop.shipping_estimate_requests(cart, [method])
      assert elem(Shop.shipping_estimate_requests(cart, [method]), 0) == %{}
      refute_received {:stub_called, :quote, _}
    end

    test "a :country service is asked with an empty destination, even with a point chosen" do
      test_pid = self()

      stub!(:country, fn request, ctx ->
        send(test_pid, {:request, request})
        {:ok, a_quote("4.35", ctx.currency)}
      end)

      method = method!()
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())

      assert %{} = estimates = estimates(cart, [method])
      assert {:ok, _} = estimates[method.uuid]

      assert_received {:request,
                       %RateRequest{destination: %Destination{} = destination, country: "US"}}

      assert destination == %Destination{}
    end

    test "a :locality service is asked for the selected method with its locality only" do
      test_pid = self()

      stub!(:locality, fn request, ctx ->
        send(test_pid, {:request, request})
        {:ok, a_quote("4.35", ctx.currency)}
      end)

      method = method!()
      cart = selected_cart!(method)

      # No locality yet: nothing to ask.
      assert estimates(cart, [method]) == %{method.uuid => :none}
      refute_received {:stub_called, :quote, _}

      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())
      assert {:ok, _} = estimates(cart, [method])[method.uuid]

      assert_received {:request, %RateRequest{destination: destination}}
      assert destination == %Destination{locality: @locality}
    end

    test "a :locality service of a method that is not selected is not asked" do
      stub!(:locality, quote_with("4.35"))
      selected = method!()
      other = method!()
      cart = selected_cart!(selected)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())
      flush_quote_calls()

      assert estimates(cart, [other]) == %{other.uuid => :none}
      refute_received {:stub_called, :quote, _}
    end

    test "the selected provider's place never reaches another provider" do
      stub!(:locality, quote_with("4.35"))
      selected = method!()
      locker = method!(provider: "other", service: "locker")
      door = method!(provider: "other", service: "door")
      cart = selected_cart!(selected)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())

      estimates = estimates(cart, [selected, locker, door])

      assert {:ok, _} = estimates[selected.uuid]
      assert {:ok, _} = estimates[locker.uuid]
      # A locality of the selected provider means nothing to another one.
      assert estimates[door.uuid] == :none

      assert_received {:other_quote, %RateRequest{service: "locker", destination: destination}}
      assert destination == %Destination{}
      refute_received {:other_quote, _}
    end

    test "the request is the cart's own request but for its destination" do
      test_pid = self()

      stub!(:country, fn request, ctx ->
        send(test_pid, {:request, request})
        {:ok, a_quote("4.35", ctx.currency)}
      end)

      method = method!(markup: "10")
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_payment_option(cart, ensure_payment_option("cod"))

      assert {:ok, _} = estimates(cart, [method])[method.uuid]
      assert_received {:request, %RateRequest{} = estimate}

      bind!(cart)
      assert_received {:request, %RateRequest{} = binding}

      assert estimate.destination == %Destination{}
      refute binding.destination == %Destination{}

      # Every field the request has, the destination aside.
      for field <- Map.keys(Map.from_struct(%RateRequest{})) -- [:destination] do
        assert Map.fetch!(estimate, field) == Map.fetch!(binding, field), "#{field} differs"
      end

      assert estimate.origin != nil and estimate.parcels != [] and estimate.cod_amount != nil
    end

    test "the selected method asks the shopper's service, another method its default" do
      test_pid = self()

      StubProvider.put(%{
        services: [
          %Service{
            key: "branch",
            label: "Branch",
            destination: :pickup_point,
            rate_scope: :country
          },
          %Service{
            key: "locker",
            label: "Locker",
            destination: :pickup_point,
            rate_scope: :country
          }
        ],
        quote: fn request, ctx ->
          send(test_pid, {:request, request})
          {:ok, a_quote("4.35", ctx.currency)}
        end
      })

      selected = method!(services: ["branch", "locker"])
      other = method!(services: ["branch", "locker"])
      cart = selected_cart!(selected)
      {:ok, cart} = Shop.set_cart_shipping_service(cart, "locker")
      flush_requests()

      estimates = estimates(cart, [selected, other])
      assert {:ok, _} = estimates[selected.uuid]
      assert {:ok, _} = estimates[other.uuid]

      assert_received {:request, %RateRequest{service: first}}
      assert_received {:request, %RateRequest{service: second}}
      assert Enum.sort([first, second]) == ["branch", "locker"]

      {requests, _scopes} = Shop.shipping_estimate_requests(cart, [selected, other])
      assert elem(requests[selected.uuid], 1).service == "locker"
      assert elem(requests[other.uuid], 1).service == "branch"
    end

    test "the scopes memo spares the provider's service list on the next call" do
      method = method!()
      other = method!(provider: "other", service: "locker")
      cart = selected_cart!(method)
      flush_services_calls()

      {requests, scopes} = Shop.shipping_estimate_requests(cart, [method, other])
      assert map_size(requests) == 2
      assert_received {:stub_called, :services, _}

      assert {^requests, ^scopes} = Shop.shipping_estimate_requests(cart, [method, other], scopes)
      refute_received {:stub_called, :services, _}

      # A changed method is looked up again.
      {:ok, moved} = Shop.update_shipping_method(method, %{name: "Renamed #{method.name}"})
      moved = %{moved | updated_at: DateTime.add(method.updated_at, 1, :second)}
      Shop.shipping_estimate_requests(cart, [moved, other], scopes)
      assert_received {:stub_called, :services, _}
    end

    test "a failed service lookup is not tried again for 30 seconds" do
      method = method!()
      cart = selected_cart!(method)
      StubProvider.put(%{services: services(:country), modes: %{services: :bad_return}})
      flush_services_calls()

      capture_log(fn ->
        assert {requests, scopes} = Shop.shipping_estimate_requests(cart, [method])
        assert requests == %{}
        assert_received {:stub_called, :services, _}

        # The page calls again with the memo: the provider is spared.
        assert {%{}, ^scopes} = Shop.shipping_estimate_requests(cart, [method], scopes)
        refute_received {:stub_called, :services, _}

        # Thirty seconds on (the memo's clock moved back), it is asked again.
        StubProvider.put(%{services: services(:country)})

        aged =
          Map.new(scopes, fn {memo_key, {:failed, at}} -> {memo_key, {:failed, at - 30_001}} end)

        assert {requests, _scopes} = Shop.shipping_estimate_requests(cart, [method], aged)
        assert map_size(requests) == 1
        assert_received {:stub_called, :services, _}
      end)
    end

    test "a provider whose service list times out is waited for once, not once per method or page" do
      start_supervised!(Cache)
      methods = for _ <- 1..3, do: method!()
      other = method!(provider: "other", service: "locker")
      cart = selected_cart!(hd(methods))
      StubProvider.put(%{services: services(:country), modes: %{services: :hang}})
      flush_services_calls()

      {requests, scopes} = Shop.shipping_estimate_requests(cart, methods ++ [other])

      # One timeout for the provider in this country; another provider is
      # asked as usual.
      assert Map.keys(requests) == [other.uuid]
      assert_received {:stub_called, :services, _}
      refute_received {:stub_called, :services, _}

      # The memo carries it to the next call, which waits for nothing.
      assert {^requests, _scopes} =
               Shop.shipping_estimate_requests(cart, methods ++ [other], scopes)

      refute_received {:stub_called, :services, _}

      # Nor does another page's first call (no memo of its own): the timeout
      # is remembered on the node.
      assert {^requests, _scopes} = Shop.shipping_estimate_requests(cart, methods ++ [other])
      refute_received {:stub_called, :services, _}

      # Once the 30 seconds are over, the provider is asked again.
      Cache.clear()
      Shop.shipping_estimate_requests(cart, methods)
      assert_received {:stub_called, :services, _}
    end

    test "a timeout the list remembers does not stop the selected method's own lookups" do
      start_supervised!(Cache)
      [method, other] = [method!(), method!()]
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())

      # The list's lookup times out: the provider is remembered as hanging.
      StubProvider.put(%{services: services(:country), modes: %{services: :hang}})
      flush_services_calls()
      Shop.shipping_estimate_requests(cart, [other])
      assert_received {:stub_called, :services, _}

      # The carrier is back. The cart's own lookups each make an attempt.
      stub!(:country, quote_with("4.00"))
      flush_services_calls()

      # The checkout gate, and the snapshot the pages show it from.
      assert Shop.shipping_quote_status(cart) == :missing
      assert_received {:stub_called, :services, _}
      assert %{status: :missing} = Shop.shipping_quote_snapshot(cart)

      # The destination check of the cart's request.
      assert {:ok, _request} = Shop.build_cart_rate_request(cart)

      # The cart's own quote.
      assert {:ok, quoted} = Shop.quote_cart_shipping(cart)
      assert Shop.shipping_quote_status(quoted) == :ok
      assert_received {:stub_called, :quote, _}

      # The list still waits for nothing until the 30 seconds are over.
      flush_services_calls()
      assert {%{}, _scopes} = Shop.shipping_estimate_requests(cart, [other])
      refute_received {:stub_called, :services, _}
    end

    test "free and pay-on-delivery rows ask no carrier" do
      free = method!(free_above: "1")
      on_delivery = method!(pay_on_delivery: true)
      cart = selected_cart!(free)

      assert estimates(cart, [free, on_delivery]) ==
               %{free.uuid => :none, on_delivery.uuid => :none}

      refute_received {:stub_called, :quote, _}
    end

    test "a cart without a country asks nothing" do
      method = method!()
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_shipping(cart, method, nil)

      assert estimates(cart, [method]) == %{method.uuid => :none}
      refute_received {:stub_called, :quote, _}
    end

    test "the key follows the request and the method" do
      method = method!()
      cart = selected_cart!(method)

      {%{} = first, _scopes} = Shop.shipping_estimate_requests(cart, [method])
      assert {^first, _scopes} = Shop.shipping_estimate_requests(cart, [method])

      {:ok, paid} = Shop.set_cart_payment_option(cart, ensure_payment_option("cod"))
      refute key(paid, method) == key(cart, method)

      # The markup changes no request, but the configuration of the method.
      pricing = %{"markup_percent" => "25", "markup_fixed" => "0", "round_to" => ""}
      block = Map.put(method.metadata["shipping_provider"], "pricing", pricing)

      {:ok, moved} =
        Shop.update_shipping_method(method, %{
          metadata: Map.put(method.metadata, "shipping_provider", block)
        })

      refute key(cart, moved) == key(cart, method)
    end
  end

  # -- failures ---------------------------------------------------------

  describe "a failed estimate" do
    test "a transient error, a crash, a timeout or a bad answer shows no price" do
      method = method!()
      cart = selected_cart!(method)

      for stub <- [
            %{quote: {:error, :offline}},
            %{quote: {:error, {:http_status, 502}}},
            %{mode: :crash},
            %{mode: :bad_return},
            %{quote: fn _request, ctx -> {:ok, a_quote("4.35", ctx.currency, :fallback)} end}
          ] do
        stub = Map.put(stub, :services, services(:country))

        capture_log(fn ->
          assert estimates(cart, [method], context_opts: [stub: stub]) ==
                   %{method.uuid => :none}
        end)
      end

      hang = %{mode: :hang, services: services(:country)}

      capture_log(fn ->
        assert estimates(cart, [method], context_opts: [stub: hang, timeout: 50]) ==
                 %{method.uuid => :none}
      end)
    end

    for reason <- [:invalid_destination, :no_rates, :rate_limited] do
      test "#{reason} shows no price, not \"Not available\"" do
        method = method!()
        cart = selected_cart!(method)
        reason = unquote(reason)

        assert Shop.present_shipping_estimate(cart, method, {:error, reason}) == :none

        assert Shop.present_shipping_estimate(cart, method, {:error, {reason, "detail"}}) ==
                 :none
      end
    end

    for reason <- [
          :too_heavy,
          :too_large,
          :service_unavailable,
          :unsupported_destination,
          :unsupported_currency
        ] do
      test "#{reason} shows the method as unavailable" do
        method = method!()
        cart = selected_cart!(method)
        reason = unquote(reason)

        assert Shop.present_shipping_estimate(cart, method, {:error, reason}) == :unavailable

        assert Shop.present_shipping_estimate(cart, method, {:error, {reason, "detail"}}) ==
                 :unavailable
      end
    end

    test "an estimate refused for its partial destination shows no price" do
      method = method!()
      cart = selected_cart!(method)
      stub!(:country, {:error, :invalid_destination})

      capture_log(fn ->
        assert estimates(cart, [method]) == %{method.uuid => :none}
      end)

      # The cart's own quote for a real place still asks for another one.
      stub!(:country, {:error, :invalid_destination})
      assert Shop.shipping_quote_status(bind!(cart)) == :needs_destination
    end

    test "a business error shows the method as unavailable, logged below info" do
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      method = method!()
      cart = selected_cart!(method)
      stub!(:country, {:error, :too_heavy})

      log =
        capture_log([level: :info], fn ->
          assert estimates(cart, [method]) == %{method.uuid => :unavailable}
        end)

      refute log =~ ":too_heavy"
    end

    test "an answer that is not one of the facade is no estimate" do
      method = method!()
      cart = selected_cart!(method)

      assert Shop.present_shipping_estimate(cart, method, :nonsense) == :none
      assert Shop.present_shipping_estimate(cart, method, {:ok, :nonsense}) == :none
    end
  end

  describe "telemetry" do
    test "an estimate is marked as one, the cart's own quote is not" do
      ref = make_ref()
      test_pid = self()
      handler = "estimates-#{inspect(ref)}"

      :telemetry.attach(
        handler,
        [:phoenix_kit_ecommerce, :shipping, :provider, :stop],
        fn _event, _measurements, metadata, _config -> send(test_pid, {ref, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      method = method!()
      cart = selected_cart!(method)

      assert {:ok, _} = estimates(cart, [method])[method.uuid]
      assert_received {^ref, %{operation: :quote, estimate: true}}

      bind!(cart)
      assert_received {^ref, %{operation: :quote} = binding}
      refute Map.has_key?(binding, :estimate)
    end

    test "a caller's option cannot make the cart's own quote an estimate" do
      start_supervised!(Cache)
      ref = attach_provider_stop()

      # No estimate could get a token now.
      :ets.insert(
        :phoenix_kit_ecommerce_shipping_rate_limit,
        {{"stub", :estimate}, 0, System.monotonic_time(:millisecond) + 3_600_000}
      )

      method = method!()
      cart = selected_cart!(method)
      {:ok, cart} = Shop.set_cart_shipping_destination(cart, branch())

      assert {:ok, quoted} = Shop.quote_cart_shipping(cart, context_opts: [estimate: true])
      assert Shop.shipping_quote_status(quoted) == :ok
      assert_received {^ref, %{operation: :quote, status: :ok} = binding}
      refute Map.has_key?(binding, :estimate)

      # The same bucket does stop an estimate.
      assert estimates(cart, [method]) == %{method.uuid => :none}
    end
  end

  # -- display only -----------------------------------------------------

  describe "nothing is stored" do
    test "estimating writes nothing to the cart and checkout still waits for the quote" do
      method = method!(markup: "10")
      other = method!(provider: "other", service: "locker")
      cart = selected_cart!(method)
      before = reload(cart)

      assert {:ok, _} = estimates(cart, [method, other])[method.uuid]

      after_estimate = reload(cart)
      assert after_estimate.metadata == before.metadata
      assert after_estimate.shipping_amount == before.shipping_amount
      assert after_estimate.total == before.total
      assert after_estimate.updated_at == before.updated_at
      assert Shop.shipping_quote_status(after_estimate) == :needs_destination
      assert Shop.shipping_quote_blocks_checkout?(after_estimate)
    end
  end

  # -- helpers ----------------------------------------------------------

  # The estimate of the selected method, then its quote once the place is
  # given: the same amount, and the amount the cart is charged.
  defp assert_same_amount(cart) do
    method = cart.shipping_method

    assert %{} = estimates = estimates(cart, [method])
    assert {:ok, %{quote_status: :estimate} = estimate} = estimates[method.uuid]

    bound = bind!(cart)
    assert Shop.shipping_quote_status(bound) == :ok
    presented = Shop.present_shipping_method(bound, method)

    assert Decimal.equal?(estimate.price, presented.price),
           "estimate #{estimate.price} != quote #{presented.price}"

    assert Decimal.equal?(estimate.price, bound.shipping_amount)
    assert Map.delete(estimate, :quote_status) == Map.delete(presented, :quote_status)
    bound
  end

  defp bind!(cart) do
    {:ok, cart} = Shop.set_cart_shipping_destination(reload(cart), branch())
    {:ok, cart} = Shop.quote_cart_shipping(cart)
    cart
  end

  defp key(cart, method) do
    {requests, _scopes} = Shop.shipping_estimate_requests(cart, [method])
    {key, _request} = requests[method.uuid]
    key
  end

  # Every method's estimate, the way a page asks and shows it: a map of
  # `{:ok, presented} | :unavailable | :none` for each of `methods`.
  defp estimates(cart, methods, opts \\ []) do
    {requests, _scopes} = Shop.shipping_estimate_requests(cart, methods)

    Map.new(methods, fn method ->
      case requests[method.uuid] do
        {_key, request} ->
          answer = Shop.request_shipping_estimate(method, request, opts)
          {method.uuid, Shop.present_shipping_estimate(cart, method, answer)}

        nil ->
          {method.uuid, :none}
      end
    end)
  end

  defp services(scope) do
    [
      %Service{
        key: "branch",
        label: "To a branch",
        destination: :pickup_point,
        lookup: :search,
        rate_scope: scope || :destination
      },
      %Service{key: "courier", label: "Courier", destination: :address}
    ]
  end

  defp stub!(scope, quote) do
    flush_quote_calls()
    StubProvider.put(%{services: services(scope), quote: quote})
  end

  defp a_quote(amount, currency \\ nil, source \\ :api),
    do: %Quote{amount: Decimal.new(amount), currency: currency, source: source}

  defp quote_with(amount, currency \\ nil) do
    fn _request, ctx -> {:ok, a_quote(amount, currency || ctx.currency)} end
  end

  defp flush_requests do
    receive do
      {:request, _} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp flush_services_calls do
    receive do
      {:stub_called, :services, _} -> flush_services_calls()
    after
      0 -> :ok
    end
  end

  defp attach_provider_stop do
    ref = make_ref()
    test_pid = self()
    handler = "estimates-stop-#{inspect(ref)}"

    :telemetry.attach(
      handler,
      [:phoenix_kit_ecommerce, :shipping, :provider, :stop],
      fn _event, _measurements, metadata, _config -> send(test_pid, {ref, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    ref
  end

  defp flush_quote_calls do
    receive do
      {:stub_called, :quote, _} -> flush_quote_calls()
    after
      0 -> :ok
    end
  end

  defp amount?(%Decimal{} = amount, expected), do: Decimal.equal?(amount, expected)
  defp amount?(_amount, _expected), do: false

  defp reload(cart), do: Shop.get_cart!(cart.uuid)

  defp branch,
    do: %Destination{locality: @locality, pickup_point: %PickupPoint{id: "P1", name: "Branch 1"}}

  defp product!(price) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new(price),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    product
  end

  # A cart with one product, the method selected for the US, no place yet.
  defp selected_cart!(method, opts \\ []) do
    {:ok, cart} = Shop.create_cart(session_id: "est-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product!(Keyword.get(opts, :price, "25.00")), 1)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")
    flush_quote_calls()
    reload(cart)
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
          "provider" => Keyword.get(opts, :provider, "stub"),
          "service" => Keyword.get(opts, :service, "branch"),
          "services" => Keyword.get(opts, :services, [Keyword.get(opts, :service, "branch")]),
          "settings" => %{"sender_city" => %{"id" => "c1", "name" => "Springfield"}},
          "pricing" => %{
            "markup_percent" => Keyword.get(opts, :markup, "0"),
            "markup_fixed" => Keyword.get(opts, :markup_fixed, "0"),
            "round_to" => Keyword.get(opts, :round_to, "")
          }
        }
      })

    method
  end

  defp ensure_payment_option(code) do
    case Billing.get_payment_option_by_code(code) do
      nil ->
        {:ok, option} =
          Billing.create_payment_option(%{
            "name" => code,
            "code" => code,
            "type" => "offline",
            "active" => true
          })

        option

      option ->
        {:ok, option} = Billing.update_payment_option(option, %{"active" => true})
        option
    end
  end

  defp with_eur_cart(fun) do
    PhoenixKit.Cache.clear(:billing_currencies)
    Repo.delete_all(Currency)

    {:ok, _usd} =
      Billing.create_currency(%{
        code: "USD",
        name: "Dollar",
        symbol: "$",
        is_default: true,
        exchange_rate: "1.0"
      })

    {:ok, _eur} =
      Billing.create_currency(%{
        code: "EUR",
        name: "Euro",
        symbol: "€",
        exchange_rate: "0.909091"
      })

    PhoenixKit.Cache.clear(:billing_currencies)
    Currency.put_request_currency("EUR")

    try do
      fun.()
    after
      Currency.put_request_currency(nil)
      PhoenixKit.Cache.clear(:billing_currencies)
    end
  end
end
