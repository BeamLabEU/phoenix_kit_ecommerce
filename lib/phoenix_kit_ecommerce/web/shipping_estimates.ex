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
      per method, country, service and locale (a failed lookup for 30
      seconds), and a lookup that timed out for the provider and country,
      on the node, for every method, page and field of the list features
      (`PhoenixKitEcommerce.shipping_estimate_requests/3`); the cart's own
      quote and the checkout gate are never held back by it. A page that stops listing the methods (another checkout
      step) keeps the answered rows, so listing them again asks nothing for
      the keys that did not change.
    * **Debounce.** Rows whose key changed show a skeleton, and one wave of
      requests is scheduled `config :phoenix_kit_ecommerce,
      :shipping_estimate_delay` milliseconds later (default 300). A change
      before then schedules it again: a run of quick changes costs one wave,
      for the last state.
    * **Waves.** A wave is ONE `start_async` named `:shipping_estimates`. It
      asks its rows `max_concurrency/0` at a time (`Task.async_stream/3`,
      its tasks linked to the async task), each bounded by `row_timeout/0`,
      and sends each answer to the page as it arrives
      (`{:shipping_estimate, wave, method_uuid, key, answer}`, taken by
      `handle_info/2`); an answer of another wave than the one asking the
      row, or for a key the row no longer has, is dropped. The selected row
      whose own quote is in effect is never in a wave. A newer wave cancels
      the one in flight (and a list without rows cancels it) and asks its
      unanswered rows again. Cancelling stops the wave and its row tasks,
      not a carrier call already made: the facade runs each provider call
      in a worker of its own, which finishes or
      times out on its own (`row_timeout/0`, or the facade's provider
      timeout) and whose answer is then dropped. So a row asked again can
      cost the carrier a second call while the first is still running; the
      debounce, the cap and the rate limit bound how often that happens.
    * **Cap.** A page starts at most `max` waves per `per_ms` milliseconds
      (`config :phoenix_kit_ecommerce, :shipping_estimate_waves, max: 20,
      per_ms: 60_000`; a value that is not such a keyword list is replaced
      by these defaults, with one warning per page). Past it the waiting
      rows show no price, and they are asked when the window frees.
    * **Carrier.** Every estimate goes through the facade's per-provider
      estimate rate limit (`PhoenixKitEcommerce.Shipping.RateLimit`). A row
      answered `:rate_limited` shows no price and is asked again by a later
      wave, up to `max_retries/0` times, `config :phoenix_kit_ecommerce,
      :shipping_estimate_retry_delay` (default 1000) milliseconds after the
      first refusal, then twice and four times that; a wave that comes
      earlier (a debounce, another row's retry) leaves it waiting for its
      time. Those waves count against the cap. Past the retries the row
      stays without a price for its key.
    * **Errors.** A row whose ask raises in the shop's own code shows no
      price, like a carrier's failure, and is logged at debug level (the
      method and the kind of error, nothing of the request).

  The raw answer is kept (`:shipping_estimates`, per method uuid
  `%{key, method, request, answer, retries, retry_at, wave, reported?}`;
  `answer` is `:queued`, `:loading`, `:capped`, `:limited`, `:failed` or
  the facade's answer); what the rows show (`:shipping_estimate_rows`, per
  method uuid `:loading`, `{:ok, presented}`, `:unavailable` or `:none`) is
  worked out
  from it for the cart as the page holds it, so a cart that arrives in
  another currency is shown in it without asking a carrier again.

  The selected method is not asked while the cart's own quote is current
  (that quote is what its row shows). A row of it that waits for a wave
  (`:queued`, `:capped`, `:limited`) when the quote comes into effect is
  dropped, and so is one being asked (`:loading`) when a newer wave stops
  the one asking it, or when the carrier's rate limit refuses it (no wave
  would ask it again): no wave would answer any of them. A row being asked
  keeps its request in flight otherwise, and its answer is kept. Once the quote
  is no longer in effect a dropped row is asked afresh. When that quote
  arrives for the same key as the estimate shown before and the carrier's
  amounts differ, the provider broke the promise of its `rate_scope`:
  `[:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]` is emitted once
  per key and page, and a warning is logged at most once an hour per method
  and service on a node (through `PhoenixKitEcommerce.Shipping.Cache`;
  without that process, every time). Both carry amounts and the method,
  nothing about the shopper.
  """

  require Logger

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 3, connected?: 1, start_async: 3]
  import PhoenixKitEcommerce.Shipping.CartQuote, only: [is_unpriced_status: 1]

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipping.{Cache, CartQuote, Quote}

  @mismatch_event [:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]
  @default_delay 300
  @default_waves [max: 20, per_ms: 60_000]
  @default_retry_delay 1_000
  @max_retries 3
  @max_concurrency 4
  @row_timeout 5_000
  @mismatch_log_ttl :timer.hours(1)
  @waiting [:queued, :loading, :capped, :limited]
  # Waiting for a wave to ask them; `:loading` rows are being asked.
  @unasked [:queued, :capped, :limited]

  @doc "How many rows of a wave are asked at the same time."
  @spec max_concurrency() :: pos_integer()
  def max_concurrency, do: @max_concurrency

  @doc "How long one row of a wave may take, in milliseconds."
  @spec row_timeout() :: pos_integer()
  def row_timeout, do: @row_timeout

  @doc """
  Whether the estimate of the method `uuid` may still change without the
  shopper doing anything: `estimates` is the page's `:shipping_estimates`,
  and the row waits for a wave (`:queued`), is being asked (`:loading`),
  waits for the cap's window (`:capped`) or for a retry after the carrier's
  rate limit (`:limited`; a row past its retries holds its final answer).
  `false` for a method without an estimate.
  """
  @spec pending?(map(), String.t()) :: boolean()
  def pending?(estimates, uuid) do
    case Map.get(estimates, uuid) do
      %{answer: answer} -> answer in @waiting
      _none -> false
    end
  end

  @doc "How many times a row the carrier's rate limit refused is asked again."
  @spec max_retries() :: pos_integer()
  def max_retries, do: @max_retries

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
  debounce timer) and `{:shipping_estimate, wave, method_uuid, key, answer}`
  (a row's answer; ignored unless the row is still being asked by that wave
  for that key).
  """
  @spec handle_info(term(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle_info({:shipping_estimates_wave, ref}, socket) do
    case state(socket) do
      %{timer: {_timer, ^ref}} = state -> start_wave(socket, %{state | timer: nil})
      _stale -> socket
    end
  end

  def handle_info({:shipping_estimate, wave, uuid, key, answer}, socket) do
    estimates = Map.get(socket.assigns, :shipping_estimates, %{})

    case Map.get(estimates, uuid) do
      %{key: ^key, answer: :loading, wave: ^wave, retries: retries} = entry
      when answer == {:error, :rate_limited} and retries < @max_retries ->
        retry_unless_bound(socket, estimates, uuid, entry)

      %{key: ^key, answer: :loading, wave: ^wave} = entry ->
        store(socket, estimates, uuid, answer, entry)

      _late_or_unknown ->
        socket
    end
  end

  # The selected row whose own quote is in effect is in no wave, so it waits
  # for no retry: dropped, it is asked afresh once that quote is no longer in
  # effect (as `drop_bound/3`).
  defp retry_unless_bound(socket, estimates, uuid, entry) do
    if uuid == bound_method_uuid(socket.assigns.cart, socket.assigns[:shipping_snapshot]) do
      socket
      |> assign(:shipping_estimates, drop_bound(estimates, uuid, [:loading]))
      |> assign_rows()
    else
      retry(socket, estimates, uuid, entry)
    end
  end

  # Not final for its key: asked again by the first wave once 1, 2, 4...
  # times `:shipping_estimate_retry_delay` have passed (a wave before then
  # leaves it waiting), which counts against the page's cap like any other.
  defp retry(socket, estimates, uuid, %{retries: retries} = entry) do
    backoff = retry_delay() * Integer.pow(2, retries)
    retry_at = System.monotonic_time(:millisecond) + backoff
    state = schedule_within(state(socket), backoff)

    socket
    |> assign(
      :shipping_estimates,
      Map.put(estimates, uuid, %{
        entry
        | answer: :limited,
          retries: retries + 1,
          retry_at: retry_at
      })
    )
    |> assign(:shipping_estimate_state, state)
    |> assign_rows()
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
    shown = Map.get(socket.assigns, :shipping_estimates, %{})
    {current, state} = park(state(socket), shown, methods)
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
              retries: 0,
              retry_at: nil,
              wave: nil,
              reported?: false
            }

            {Map.put(acc, uuid, entry), true}
        end
      end)

    # Its own quote is in effect: no wave asks a waiting row of it.
    estimates = drop_bound(estimates, bound, @unasked)

    socket
    |> assign(:shipping_estimates, estimates)
    |> next_wave(state, estimates, changed?)
    |> report_mismatch(bound, snapshot)
    |> assign_rows()
  end

  # A page that stops listing the methods (another step of the checkout)
  # keeps the answers it had, so listing them again for the same keys asks
  # nothing; only answered rows are kept (a wave in flight is stopped), and
  # the next list takes them back or drops them.
  defp park(state, shown, []) do
    answered =
      for {uuid, %{answer: answer} = entry} <- shown,
          answer not in @waiting,
          into: %{},
          do: {uuid, entry}

    {%{}, %{state | parked: Map.merge(state.parked, answered)}}
  end

  defp park(state, shown, _methods), do: {Map.merge(state.parked, shown), %{state | parked: %{}}}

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
      %{
        signature: nil,
        requests: %{},
        scopes: %{},
        timer: nil,
        waves: [],
        parked: %{},
        warned?: false
      }
  end

  # A newer change replaces the pending wave: the latest state wins. No
  # delay is a message to self, in the mailbox before anything after it.
  defp schedule(state, delay) do
    ref = make_ref()
    message = {:shipping_estimates_wave, ref}

    timer =
      if delay == 0,
        do: send(self(), message) && nil,
        else: Process.send_after(self(), message, delay)

    %{cancel_timer(state) | timer: {timer, ref}}
  end

  defp cancel_timer(%{timer: {timer, _ref}} = state) when is_reference(timer) do
    Process.cancel_timer(timer)
    state
  end

  defp cancel_timer(state), do: state

  # A retry due within `delay`: the pending wave stays when it comes no
  # later (it leaves the row waiting if it comes before its time).
  defp schedule_within(%{timer: {timer, _ref}} = state, delay) do
    left = if is_reference(timer), do: Process.read_timer(timer), else: 0

    if is_integer(left) and left <= delay, do: state, else: schedule(state, delay)
  end

  defp schedule_within(state, delay), do: schedule(state, delay)

  defp start_wave(socket, state) do
    now = System.monotonic_time(:millisecond)
    {{max_waves, per_ms}, state} = waves(state)
    state = %{state | waves: Enum.filter(state.waves, &(now - &1 < per_ms))}
    snapshot = socket.assigns[:shipping_snapshot]
    # The selected row whose own quote is in effect shows that quote.
    bound = bound_method_uuid(socket.assigns.cart, snapshot)
    estimates = socket.assigns.shipping_estimates

    {waiting, later} =
      estimates
      |> Enum.filter(fn {uuid, %{answer: answer}} -> answer in @waiting and uuid != bound end)
      |> Enum.split_with(fn {_uuid, entry} -> due?(entry, now) end)

    socket =
      cond do
        not Enum.any?(waiting, fn {_uuid, entry} -> entry.answer != :loading end) ->
          socket
          |> assign(:shipping_estimates, estimates)
          |> assign(:shipping_estimate_state, state)

        length(state.waves) >= max_waves ->
          capped =
            for {uuid, %{answer: answer} = entry} <- waiting,
                answer != :loading,
                into: estimates,
                do: {uuid, %{entry | answer: :capped}}

          socket
          |> assign(:shipping_estimates, capped)
          |> assign(
            :shipping_estimate_state,
            schedule(state, per_ms - (now - Enum.min(state.waves)))
          )

        true ->
          launch(socket, estimates, waiting, bound, %{state | waves: [now | state.waves]})
      end

    socket
    |> assign(
      :shipping_estimate_state,
      retry_later(socket.assigns.shipping_estimate_state, later, now)
    )
    |> assign_rows()
  end

  # One wave for the waiting rows. It stops the one in flight, so a bound
  # row that one was asking would wait for ever: it is dropped.
  defp launch(socket, estimates, waiting, bound, state) do
    wave = make_ref()
    rows = for {uuid, entry} <- waiting, do: {uuid, entry.key, entry.method, entry.request}

    loading =
      for {uuid, entry} <- waiting,
          into: estimates,
          do: {uuid, %{entry | answer: :loading, wave: wave}}

    page = self()
    locale = Gettext.get_locale(PhoenixKitEcommerce.Gettext)

    socket
    |> cancel_async(:shipping_estimates, {:shutdown, :superseded})
    |> start_async(:shipping_estimates, fn -> run_wave(page, wave, rows, locale) end)
    |> assign(:shipping_estimates, drop_bound(loading, bound, [:loading]))
    |> assign(:shipping_estimate_state, state)
  end

  # The selected row whose own quote is in effect is never in a wave: a row
  # of it in one of `answers` would wait for ever, so it is dropped (and
  # asked afresh once the quote is no longer in effect).
  defp drop_bound(estimates, bound, answers) do
    case estimates do
      %{^bound => %{answer: answer}} ->
        if answer in answers, do: Map.delete(estimates, bound), else: estimates

      _none ->
        estimates
    end
  end

  # A limited row is asked once its backoff is over.
  defp due?(%{answer: :limited, retry_at: at}, now) when is_integer(at), do: at <= now
  defp due?(_entry, _now), do: true

  # The rows a wave left waiting for their backoff keep a timer for it.
  defp retry_later(state, [], _now), do: state

  defp retry_later(state, later, now) do
    at = later |> Enum.map(fn {_uuid, entry} -> entry.retry_at end) |> Enum.min()
    schedule_within(state, max(at - now, 0))
  end

  # Runs in the wave's async task; the row tasks are linked to it.
  defp run_wave(page, wave, rows, locale) do
    rows
    |> Task.async_stream(
      fn {uuid, key, method, request} -> {uuid, key, ask(uuid, method, request, locale)} end,
      max_concurrency: @max_concurrency,
      timeout: @row_timeout + 1_000,
      on_timeout: :kill_task,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Enum.each(&report_row(&1, page, wave))
  end

  @doc false
  # One result of the wave's stream, sent to the page: a row the stream gave
  # up on (its time ran out) is a failed row.
  @spec report_row(term(), pid(), reference()) :: term()
  def report_row({:ok, {uuid, key, answer}}, page, wave),
    do: send(page, {:shipping_estimate, wave, uuid, key, answer})

  def report_row({:exit, {{uuid, key, _method, _request}, _reason}}, page, wave),
    do: send(page, {:shipping_estimate, wave, uuid, key, :failed})

  # A row task that crashed would take the wave, and the page linked to it,
  # down with it: a failure of a row stays a failed row. (Provider code is
  # already isolated by the facade; this covers the shop's own code.) The log
  # names the method and the kind of error, never the request.
  defp ask(uuid, method, request, locale) do
    Shop.request_shipping_estimate(method, request,
      locale: locale,
      context_opts: [timeout: @row_timeout]
    )
  catch
    kind, reason ->
      Logger.debug(fn ->
        "Shipping estimate of method #{uuid} raised (#{kind}: #{error_name(kind, reason)})"
      end)

      :failed
  end

  defp error_name(:error, reason), do: inspect(Exception.normalize(:error, reason, []).__struct__)
  defp error_name(_kind, reason) when is_atom(reason), do: inspect(reason)
  defp error_name(_kind, _reason), do: "term"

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

  defp retry_delay do
    case Application.get_env(:phoenix_kit_ecommerce, :shipping_estimate_retry_delay) do
      delay when is_integer(delay) and delay > 0 -> delay
      _unset -> @default_retry_delay
    end
  end

  # The configured cap, or the defaults with one warning per page for a
  # value that is not a keyword list of `max`/`per_ms` positive integers.
  defp waves(state) do
    configured = Application.get_env(:phoenix_kit_ecommerce, :shipping_estimate_waves, [])

    cond do
      valid_waves?(configured) ->
        {cap(Keyword.merge(@default_waves, configured)), state}

      state.warned? ->
        {cap(@default_waves), state}

      true ->
        Logger.warning(
          "config :phoenix_kit_ecommerce, :shipping_estimate_waves is #{inspect(configured)}; " <>
            "expected a keyword list of max and per_ms (positive integers), " <>
            "using #{inspect(@default_waves)}"
        )

        {cap(@default_waves), %{state | warned?: true}}
    end
  end

  defp cap(waves), do: {Keyword.fetch!(waves, :max), Keyword.fetch!(waves, :per_ms)}

  defp valid_waves?(configured) do
    is_list(configured) and Keyword.keyword?(configured) and
      Enum.all?(configured, fn {name, value} ->
        Keyword.has_key?(@default_waves, name) and is_integer(value) and value > 0
      end)
  end

  # The selected method whose own quote is in effect: its row shows that.
  defp bound_method_uuid(%{shipping_method_uuid: uuid}, %{status: status})
       when is_binary(uuid) and not is_unpriced_status(status),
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
  defp row(_cart, %{answer: answer}) when answer in [:capped, :limited, :failed], do: :none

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
