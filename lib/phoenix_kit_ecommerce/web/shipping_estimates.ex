defmodule PhoenixKitEcommerce.Web.ShippingEstimates do
  @moduledoc """
  The estimates of a page's list of shipping methods (see
  `PhoenixKitEcommerce.shipping_estimates/3`), shared by the cart page and
  the checkout.

  A row is asked once per state of the cart, method and provider (the key of
  `PhoenixKitEcommerce.shipping_estimate_requests/2`), in a `start_async`
  named `{:shipping_estimate, method_uuid}`, and only on a connected socket:
  a re-render or an event that changes nothing the request depends on asks
  no carrier. The page's `handle_async/3` hands those results to
  `handle_async/3` here; a result for a key that is no longer the row's is
  dropped.

  The raw answer is kept (`:shipping_estimates`, per method uuid
  `%{key, method, answer, reported?}`, `answer` is `:loading`, the facade's
  answer or `:failed`); what the rows show (`:shipping_estimate_rows`, per method uuid
  `:loading`, `{:ok, presented}`, `:unavailable` or `:none`) is worked out
  from it for the cart as the page holds it, so a cart that arrives in
  another currency is shown in it without asking a carrier again.

  The selected method is not asked while the cart's own quote is current
  (that quote is what its row shows). When that quote arrives for the same
  key as the estimate shown before and the carrier's amounts differ, the
  provider broke the promise of its `rate_scope`:
  `[:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]` is emitted and a
  warning logged, once per key (amounts and the method uuid, nothing about
  the shopper).
  """

  require Logger

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, start_async: 3]

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipping.{CartQuote, Quote}

  @unpriced_statuses [:needs_destination, :missing, :stale]
  @mismatch_event [:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]

  @doc """
  Brings the estimates of `methods` up to date with the page's `:cart`;
  `snapshot` is the cart's `PhoenixKitEcommerce.shipping_quote_snapshot/2`.
  Rows whose key did not change keep their answer (or their request in
  flight); `[]` drops them all.
  """
  @spec refresh(Phoenix.LiveView.Socket.t(), [map()], map() | nil) :: Phoenix.LiveView.Socket.t()
  def refresh(socket, methods, snapshot) do
    cart = socket.assigns.cart
    current = Map.get(socket.assigns, :shipping_estimates, %{})
    asks = if methods == [], do: %{}, else: Shop.shipping_estimate_requests(cart, methods)
    by_uuid = Map.new(methods, &{&1.uuid, &1})
    bound = bound_method_uuid(cart, snapshot)

    {socket, estimates} =
      Enum.reduce(asks, {socket, %{}}, fn {uuid, {key, request}}, {socket, acc} ->
        method = Map.fetch!(by_uuid, uuid)

        case Map.get(current, uuid) do
          %{key: ^key} = entry ->
            {socket, Map.put(acc, uuid, %{entry | method: method})}

          _other when uuid == bound ->
            {socket, acc}

          _other ->
            ask(socket, acc, method, key, request)
        end
      end)

    socket
    |> assign(:shipping_estimates, estimates)
    |> report_mismatch(bound, snapshot)
    |> assign_rows()
  end

  @doc """
  Takes the result of the `start_async` named `{:shipping_estimate,
  method_uuid}`. A result for a key the row no longer has is ignored.
  """
  @spec handle_async({:shipping_estimate, String.t()}, term(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def handle_async({:shipping_estimate, uuid}, result, socket) do
    estimates = Map.get(socket.assigns, :shipping_estimates, %{})

    case {Map.get(estimates, uuid), result} do
      {%{key: key} = entry, {:ok, {key, answer}}} ->
        store(socket, estimates, uuid, %{entry | answer: answer})

      {%{answer: :loading} = entry, {:exit, _reason}} ->
        store(socket, estimates, uuid, %{entry | answer: :failed})

      _late_or_unknown ->
        socket
    end
  end

  defp store(socket, estimates, uuid, entry) do
    socket
    |> assign(:shipping_estimates, Map.put(estimates, uuid, entry))
    |> report_mismatch(
      bound_method_uuid(socket.assigns.cart, socket.assigns[:shipping_snapshot]),
      socket.assigns[:shipping_snapshot]
    )
    |> assign_rows()
  end

  defp ask(socket, acc, method, key, request) do
    if connected?(socket) do
      locale = Gettext.get_locale(PhoenixKitEcommerce.Gettext)

      socket =
        start_async(socket, {:shipping_estimate, method.uuid}, fn ->
          {key, Shop.request_shipping_estimate(method, request, locale: locale)}
        end)

      {socket,
       Map.put(acc, method.uuid, %{key: key, method: method, answer: :loading, reported?: false})}
    else
      {socket, acc}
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

  defp row(_cart, %{answer: :loading}), do: :loading
  defp row(_cart, %{answer: :failed}), do: :none

  defp row(cart, %{method: method, answer: answer}),
    do: Shop.present_shipping_estimate(cart, method, answer)

  # Once per key: the cart's own quote came back with another amount than
  # the estimate shown for the same request.
  defp report_mismatch(socket, nil, _snapshot), do: socket

  defp report_mismatch(socket, uuid, %{status: :ok, entry: %{quote: %Quote{} = bound}}) do
    estimates = socket.assigns.shipping_estimates

    with %{answer: {:ok, %Quote{} = estimate}, method: method} = entry <- estimates[uuid],
         false <- entry.reported?,
         true <- comparable?(estimate, bound, socket.assigns.cart),
         false <- Decimal.equal?(estimate.amount, bound.amount) do
      emit_mismatch(method, estimate, bound, socket.assigns.cart)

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

  defp emit_mismatch(method, estimate, bound, cart) do
    provider = CartQuote.provider(method)

    :telemetry.execute(@mismatch_event, %{count: 1}, %{
      method_uuid: method.uuid,
      provider: provider,
      estimate_amount: estimate.amount,
      estimate_currency: currency(estimate, cart),
      quote_amount: bound.amount,
      quote_currency: currency(bound, cart)
    })

    Logger.warning(
      "Shipping estimate of method #{method.uuid} (provider #{provider}) was " <>
        "#{estimate.amount} #{currency(estimate, cart)}, its quote " <>
        "#{bound.amount} #{currency(bound, cart)}: the provider's rate_scope does not hold"
    )
  end
end
