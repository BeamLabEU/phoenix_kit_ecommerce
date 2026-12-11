defmodule PhoenixKitEcommerce.Web.ShippingEstimates do
  @moduledoc """
  The estimates of a page's list of shipping methods (see
  `PhoenixKitEcommerce.shipping_estimate_requests/3`), shared by the cart page
  and the checkout.

  A row is asked once per state of the cart, method and provider (the key of
  `PhoenixKitEcommerce.shipping_estimate_requests/3`), and only on a connected
  socket. The work a page causes is bounded:

    * **Requests.** `refresh/3` works the requests out again only when the
      cart, the methods or the locale changed; an event that changes none of
      them reads nothing. The scope of each method's service is remembered
      per method, country, service and locale.
    * **Debounce.** Rows whose key changed show a skeleton, and one wave of
      requests is scheduled `config :phoenix_kit_ecommerce,
      :shipping_estimate_delay` milliseconds later (default 300). A change
      before then schedules it again: a run of quick changes costs one wave,
      for the last state.
    * **Waves.** A wave is ONE `start_async` named `:shipping_estimates`. It
      asks its rows `max_concurrency/0` at a time (`Task.async_stream/3`
      linked to the async task, so nothing outlives the page), each bounded
      by `row_timeout/0`, and sends each answer to the page as it arrives
      (`{:shipping_estimate, method_uuid, key, answer}`, taken by
      `handle_info/2`). A newer wave cancels the one in flight and asks its
      unanswered rows again; an answer for a key the row no longer has is
      dropped.
    * **Cap.** A page starts at most `max` waves per `per_ms` milliseconds
      (`config :phoenix_kit_ecommerce, :shipping_estimate_waves, max: 20,
      per_ms: 60_000`). Past it the waiting rows show no price, and they are
      asked when the window frees.
    * **Carrier.** Every estimate goes through the facade's per-provider
      estimate rate limit (`PhoenixKitEcommerce.Shipping.RateLimit`).

  The raw answer is kept (`:shipping_estimates`, per method uuid
  `%{key, method, request, answer, reported?}`; `answer` is `:queued`,
  `:loading`, `:capped`, `:failed` or the facade's answer); what the rows
  show (`:shipping_estimate_rows`, per method uuid `:loading`,
  `{:ok, presented}`, `:unavailable` or `:none`) is worked out from it for
  the cart as the page holds it, so a cart that arrives in another currency
  is shown in it without asking a carrier again.

  The selected method is not asked while the cart's own quote is current
  (that quote is what its row shows). When that quote arrives for the same
  key as the estimate shown before and the carrier's amounts differ, the
  provider broke the promise of its `rate_scope`:
  `[:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]` is emitted once
  per key and page, and a warning is logged at most once an hour per method
  and service on a node (through `PhoenixKitEcommerce.Shipping.Cache`;
  without that process, every time). Both carry amounts and the method,
  nothing about the shopper.
  """

  require Logger

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 3, connected?: 1, start_async: 3]

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipping.{Cache, CartQuote, Quote}

  @unpriced_statuses [:needs_destination, :missing, :stale]
  @mismatch_event [:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]
  @default_delay 300
  @default_waves [max: 20, per_ms: 60_000]
  @max_concurrency 4
  @row_timeout 5_000
  @mismatch_log_ttl :timer.hours(1)

  @doc "How many rows of a wave are asked at the same time."
  @spec max_concurrency() :: pos_integer()
  def max_concurrency, do: @max_concurrency

  @doc "How long one row of a wave may take, in milliseconds."
  @spec row_timeout() :: pos_integer()
  def row_timeout, do: @row_timeout

  @doc """
  Brings the estimates of `methods` up to date with the page's `:cart`;
  `snapshot` is the cart's `PhoenixKitEcommerce.shipping_quote_snapshot/2`.
  Rows whose key did not change keep their answer (or their request in
  flight); `[]` drops them all. Does nothing but empty the rows on a socket
  that is not connected.
  """
  @spec refresh(Phoenix.LiveView.Socket.t(), [map()], map() | nil) :: Phoenix.LiveView.Socket.t()
  def refresh(socket, methods, snapshot) do
    if connected?(socket),
      do: update(socket, methods, snapshot),
      else: socket |> assign(:shipping_estimates, %{}) |> assign(:shipping_estimate_rows, %{})
  end

  @doc """
  Takes the messages of the estimates: `{:shipping_estimates_wave, ref}` (the
  debounce timer) and `{:shipping_estimate, method_uuid, key, answer}` (a
  row's answer; ignored unless the row still waits for that key).
  """
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle_info({:shipping_estimates_wave, ref}, socket) do
    case state(socket) do
      %{timer: {_timer, ^ref}} = state -> start_wave(socket, %{state | timer: nil})
      _stale -> socket
    end
  end

  def handle_info({:shipping_estimate, uuid, key, answer}, socket) do
    estimates = Map.get(socket.assigns, :shipping_estimates, %{})

    case Map.get(estimates, uuid) do
      %{key: ^key, answer: :loading} = entry -> store(socket, estimates, uuid, answer, entry)
      _late_or_unknown -> socket
    end
  end

  @doc """
  Takes the end of the wave (`handle_async(:shipping_estimates, result,
  socket)`): a row the wave left without an answer (the wave crashed or was
  killed) shows no price instead of a skeleton.
  """
  @spec handle_async(term(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle_async(_result, socket) do
    estimates =
      socket.assigns
      |> Map.get(:shipping_estimates, %{})
      |> Map.new(fn
        {uuid, %{answer: :loading} = entry} -> {uuid, %{entry | answer: :failed}}
        other -> other
      end)

    socket
    |> assign(:shipping_estimates, estimates)
    |> assign_rows()
  end

  defp update(socket, methods, snapshot) do
    cart = socket.assigns.cart
    state = state(socket)
    current = Map.get(socket.assigns, :shipping_estimates, %{})
    bound = bound_method_uuid(cart, snapshot)
    state = requests(state, cart, methods)
    by_uuid = Map.new(methods, &{&1.uuid, &1})

    {estimates, changed?} =
      Enum.reduce(state.requests, {%{}, false}, fn {uuid, {key, request}}, {acc, changed?} ->
        method = Map.fetch!(by_uuid, uuid)

        case Map.get(current, uuid) do
          %{key: ^key} = entry ->
            {Map.put(acc, uuid, %{entry | method: method}), changed?}

          _other when uuid == bound ->
            {acc, changed?}

          _other ->
            entry = %{
              key: key,
              method: method,
              request: request,
              answer: :queued,
              reported?: false
            }

            {Map.put(acc, uuid, entry), true}
        end
      end)

    socket
    |> assign(:shipping_estimates, estimates)
    |> next_wave(state, estimates, changed?)
    |> report_mismatch(bound, snapshot)
    |> assign_rows()
  end

  # A changed row schedules a wave; a list without rows stops all of it.
  defp next_wave(socket, state, _estimates, true),
    do: assign(socket, :shipping_estimate_state, schedule(state, delay()))

  defp next_wave(socket, state, estimates, false) when estimates == %{} do
    socket
    |> cancel_async(:shipping_estimates, {:shutdown, :cancel})
    |> assign(:shipping_estimate_state, %{cancel_timer(state) | timer: nil})
  end

  defp next_wave(socket, state, _estimates, false),
    do: assign(socket, :shipping_estimate_state, state)

  # The requests, worked out again only when what they depend on changed.
  defp requests(state, cart, methods) do
    signature = {cart, methods, Gettext.get_locale(PhoenixKitEcommerce.Gettext)}

    cond do
      methods == [] ->
        %{state | requests: %{}, signature: nil}

      signature == state.signature ->
        state

      true ->
        {requests, scopes} = Shop.shipping_estimate_requests(cart, methods, state.scopes)
        %{state | requests: requests, scopes: scopes, signature: signature}
    end
  end

  defp state(socket) do
    Map.get(socket.assigns, :shipping_estimate_state) ||
      %{signature: nil, requests: %{}, scopes: %{}, timer: nil, waves: []}
  end

  # A newer change replaces the pending wave: the latest state wins.
  defp schedule(state, delay) do
    ref = make_ref()
    timer = Process.send_after(self(), {:shipping_estimates_wave, ref}, delay)
    %{cancel_timer(state) | timer: {timer, ref}}
  end

  defp cancel_timer(%{timer: {timer, _ref}} = state) do
    Process.cancel_timer(timer)
    state
  end

  defp cancel_timer(state), do: state

  defp start_wave(socket, state) do
    now = System.monotonic_time(:millisecond)
    [max: max, per_ms: per_ms] = waves()
    recent = Enum.filter(state.waves, &(now - &1 < per_ms))
    estimates = socket.assigns.shipping_estimates

    waiting =
      for {uuid, %{answer: answer} = entry} <- estimates,
          answer in [:queued, :loading, :capped],
          do: {uuid, entry}

    cond do
      not Enum.any?(waiting, fn {_uuid, entry} -> entry.answer in [:queued, :capped] end) ->
        assign(socket, :shipping_estimate_state, %{state | waves: recent})

      length(recent) >= max ->
        capped =
          for {uuid, %{answer: answer} = entry} <- waiting,
              answer != :loading,
              into: estimates,
              do: {uuid, %{entry | answer: :capped}}

        state = schedule(%{state | waves: recent}, per_ms - (now - Enum.min(recent)))

        socket
        |> assign(:shipping_estimates, capped)
        |> assign(:shipping_estimate_state, state)
        |> assign_rows()

      true ->
        rows = for {uuid, entry} <- waiting, do: {uuid, entry.key, entry.method, entry.request}

        loading =
          for {uuid, entry} <- waiting, into: estimates, do: {uuid, %{entry | answer: :loading}}

        page = self()
        locale = Gettext.get_locale(PhoenixKitEcommerce.Gettext)

        socket
        |> cancel_async(:shipping_estimates, {:shutdown, :superseded})
        |> start_async(:shipping_estimates, fn -> run_wave(page, rows, locale) end)
        |> assign(:shipping_estimates, loading)
        |> assign(:shipping_estimate_state, %{state | waves: [now | recent]})
        |> assign_rows()
    end
  end

  # Runs in the wave's async task; the row tasks are linked to it.
  defp run_wave(page, rows, locale) do
    rows
    |> Task.async_stream(
      fn {uuid, key, method, request} -> {uuid, key, ask(method, request, locale)} end,
      max_concurrency: @max_concurrency,
      timeout: @row_timeout + 1_000,
      on_timeout: :kill_task,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Enum.each(fn
      {:ok, {uuid, key, answer}} ->
        send(page, {:shipping_estimate, uuid, key, answer})

      {:exit, {{uuid, key, _method, _request}, _reason}} ->
        send(page, {:shipping_estimate, uuid, key, :failed})
    end)
  end

  # A row task that crashed would take the wave, and the page linked to it,
  # down with it: a failure of a row stays a failed row. (Provider code is
  # already isolated by the facade; this covers the shop's own code.)
  defp ask(method, request, locale) do
    Shop.request_shipping_estimate(method, request,
      locale: locale,
      context_opts: [timeout: @row_timeout]
    )
  catch
    _kind, _reason -> :failed
  end

  defp store(socket, estimates, uuid, answer, entry) do
    snapshot = socket.assigns[:shipping_snapshot]

    socket
    |> assign(:shipping_estimates, Map.put(estimates, uuid, %{entry | answer: answer}))
    |> report_mismatch(bound_method_uuid(socket.assigns.cart, snapshot), snapshot)
    |> assign_rows()
  end

  defp delay do
    case Application.get_env(:phoenix_kit_ecommerce, :shipping_estimate_delay) do
      delay when is_integer(delay) and delay >= 0 -> delay
      _unset -> @default_delay
    end
  end

  defp waves do
    configured = Application.get_env(:phoenix_kit_ecommerce, :shipping_estimate_waves, [])

    for {name, default} <- @default_waves do
      case Keyword.get(configured, name) do
        value when is_integer(value) and value > 0 -> {name, value}
        _unset -> {name, default}
      end
    end
  end

  # The selected method whose own quote is in effect: its row shows that.
  defp bound_method_uuid(%{shipping_method_uuid: uuid}, %{status: status})
       when is_binary(uuid) and status not in @unpriced_statuses,
       do: uuid

  defp bound_method_uuid(_cart, _snapshot), do: nil

  defp assign_rows(socket) do
    cart = socket.assigns.cart

    rows =
      Map.new(socket.assigns.shipping_estimates, fn {uuid, entry} ->
        {uuid, row(cart, entry)}
      end)

    assign(socket, :shipping_estimate_rows, rows)
  end

  defp row(_cart, %{answer: answer}) when answer in [:queued, :loading], do: :loading
  defp row(_cart, %{answer: answer}) when answer in [:capped, :failed], do: :none

  defp row(cart, %{method: method, answer: answer}),
    do: Shop.present_shipping_estimate(cart, method, answer)

  # Once per key: the cart's own quote came back with another amount than
  # the estimate shown for the same request.
  defp report_mismatch(socket, nil, _snapshot), do: socket

  defp report_mismatch(socket, uuid, %{status: :ok, entry: %{quote: %Quote{} = bound}}) do
    estimates = socket.assigns.shipping_estimates

    with %{answer: {:ok, %Quote{} = estimate}} = entry <- estimates[uuid],
         false <- entry.reported?,
         true <- comparable?(estimate, bound, socket.assigns.cart),
         false <- Decimal.equal?(estimate.amount, bound.amount) do
      emit_mismatch(entry, estimate, bound, socket.assigns.cart)

      assign(
        socket,
        :shipping_estimates,
        Map.put(estimates, uuid, %{entry | reported?: true})
      )
    else
      _ -> socket
    end
  end

  defp report_mismatch(socket, _uuid, _snapshot), do: socket

  # Both in the same currency (a missing one is the request's, the base).
  defp comparable?(estimate, bound, cart) do
    currency(estimate, cart) == currency(bound, cart) and match?(%Decimal{}, estimate.amount) and
      match?(%Decimal{}, bound.amount) and estimate.source != :fallback and
      bound.source != :fallback
  end

  defp currency(%Quote{currency: nil}, cart), do: cart.base_currency
  defp currency(%Quote{currency: currency}, _cart), do: currency

  defp emit_mismatch(%{method: method, request: request}, estimate, bound, cart) do
    provider = CartQuote.provider(method)

    :telemetry.execute(@mismatch_event, %{count: 1}, %{
      method_uuid: method.uuid,
      provider: provider,
      estimate_amount: estimate.amount,
      estimate_currency: currency(estimate, cart),
      quote_amount: bound.amount,
      quote_currency: currency(bound, cart)
    })

    # At most once an hour per method and service on this node.
    Cache.fetch(
      {:shipping_estimate_mismatch, method.uuid, request.service},
      @mismatch_log_ttl,
      fn ->
        Logger.warning(
          "Shipping estimate of method #{method.uuid} (provider #{provider}, service " <>
            "#{request.service}) was #{estimate.amount} #{currency(estimate, cart)}, its quote " <>
            "#{bound.amount} #{currency(bound, cart)}: the provider's rate_scope does not hold"
        )

        {:ok, :logged}
      end
    )
  end
end
