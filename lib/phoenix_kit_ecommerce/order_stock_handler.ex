defmodule PhoenixKitEcommerce.OrderStockHandler do
  @moduledoc """
  Billing's durable order-event handler for this module
  (`PhoenixKitBilling.OrderEvents`, declared by
  `PhoenixKitEcommerce.billing_order_event_handlers/0`).

  ## Paid

  When a shop order becomes paid and stock tracking is in force, one goods issue
  takes its goods out of the default warehouse: reason `"sale"`, the order number
  as `external_ref`, the order as a source reference. Billing delivers an event
  at least once and the `external_ref` makes a redelivery harmless. An order paid
  through its invoice fires billing's invoice event as well; only this order
  event writes stock off, so it happens once.

  The money is already taken, so a line stock does not cover never fails the
  job: the goods issue is all or nothing, nothing is posted, and the keeper is
  told once (the mark on the locked order, committed with the notification,
  makes a redelivery silent). The keeper posts the issue by hand, from the order.

  A write-off that takes an item to or below its Warehouse minimum tells the
  keeper too (`StockTracking.crossed_minimum/1`), once per crossing. That
  reminder is best-effort and follows the posting: a delivery that finds the
  sale already posted sends none.

  A `:paid` delivered after the order was refunded finds nothing to write off.

  ## Refunded

  Billing moves a paid order only to `"refunded"` (a paid order is never
  cancelled), and a refund does not say whether the goods came back. When the
  order's sale was posted, `StockTracking.refund_action/0` decides: `"notify"`
  (the default) tells the keeper once, `"receipt"` posts a goods receipt that
  puts the same quantities back where they were taken from, idempotent on
  `"<order number>/return"`. A receipt Warehouse refuses tells the keeper
  instead, so the job never retries against a refusal that will not change.
  An order that was short when paid had nothing written off automatically; the
  keeper may have issued it by hand, so it is told whatever the setting.

  The `:paid` and `:refunded` deliveries are separate jobs and can overlap, so a
  `:refunded` can run before the sale it should give back is posted. The `:paid`
  delivery therefore reads the order again once its write-off is settled, and a
  refund that landed meanwhile is handled there. Both paths are idempotent, so
  the refund is handled once whichever runs first.

  `:cancelled` changes nothing: only an unpaid order is cancelled, and nothing
  was written off for it.
  """

  import Ecto.Query, only: [from: 2]
  import PhoenixKit.RepoHelper, only: [repo: 0]

  require Logger

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce.Events
  alias PhoenixKitEcommerce.Notifications
  alias PhoenixKitEcommerce.StockTracking
  alias PhoenixKitEcommerce.WarehouseSourceKind

  @flagged_key "_shop_stock_short"
  @refund_told_key "_shop_refund_stock_told"

  @spec handle_order_event(atom(), map()) :: :ok | {:error, term()}
  def handle_order_event(
        :paid,
        %{status: "paid", metadata: %{"source" => "shop_checkout"}} = order
      ) do
    case StockTracking.location() do
      nil ->
        :ok

      location ->
        order |> goods_lines(&WarehouseSourceKind.item_lines/1) |> write_off(order, location)
    end
  end

  def handle_order_event(
        :refunded,
        %{status: "refunded", metadata: %{"source" => "shop_checkout"} = metadata} = order
      ) do
    case StockTracking.sale_issue(order.order_number) do
      nil when is_map_key(metadata, @flagged_key) -> tell_refund(order, :not_written_off)
      nil -> :ok
      issue -> give_back(order, issue, StockTracking.refund_action())
    end
  end

  def handle_order_event(_event, _order), do: :ok

  # What does not ship is not goods; `item_lines` leaves out the rest of what
  # no warehouse item stands for, and sums the lines of an item (or of an item
  # and its options, as the shop is set).
  defp goods_lines(order, item_lines) do
    order.line_items
    |> List.wrap()
    |> Enum.reject(&(&1["requires_shipping"] == false))
    |> item_lines.()
    |> Enum.map(&Map.put(&1, "issued_quantity", &1["required_quantity"]))
  end

  defp write_off([], _order, _location), do: :ok

  defp write_off(lines, order, location) do
    case StockTracking.post_sale(order, lines, location) do
      {:ok, issue} ->
        after_posting(issue, :issued)
        settle_refund(order.uuid)

      {:ok, :already_posted, _issue} ->
        settle_refund(order.uuid)

      {:error, {:insufficient_stock, short}} ->
        flag(order.uuid, named(short, lines))
        settle_refund(order.uuid)

      {:error, reason} ->
        retry_summed(reason, lines, order, location)
    end
  end

  # A paid order has to leave stock even when Warehouse does not take its
  # options: the same order again, one summed line per item. Those lines carry
  # no options, so this happens once.
  defp retry_summed(reason, lines, order, location) do
    if line_refusal?(reason) and Enum.any?(lines, &Map.has_key?(&1, "options")) do
      Logger.warning(
        "[Shop] Warehouse refused the product options of order #{order.order_number} " <>
          "(#{inspect(reason)}): writing it off with one line per item"
      )

      order
      |> goods_lines(&WarehouseSourceKind.summed_item_lines/1)
      |> write_off(order, location)
    else
      {:error, reason}
    end
  end

  defp line_refusal?(:invalid_lines), do: true
  defp line_refusal?({:duplicate_lines, _item_uuids}), do: true
  defp line_refusal?(_reason), do: false

  # The `:paid` and `:refunded` deliveries are separate jobs and can overlap. A
  # refund that commits while this one is writing off sends a `:refunded` that
  # may find neither the sale nor the short mark yet, and end. So the order is
  # read again once the write-off is settled: refunded by now, its refund is
  # handled here. Both steps are idempotent (`external_ref`, the told mark), so
  # a `:refunded` that does see the sale changes nothing a second time.
  defp settle_refund(order_uuid) do
    case Billing.get_order(order_uuid) do
      %{status: "refunded"} = refunded -> handle_order_event(:refunded, refunded)
      _still_paid -> :ok
    end
  end

  # Open product pages show the new stock; the reminder follows a fresh
  # write-off only.
  defp after_posting(document, change) do
    document.lines
    |> Enum.map(& &1["item_uuid"])
    |> Enum.uniq()
    |> Enum.each(&broadcast_stock(&1, change))

    if change == :issued,
      do: document |> StockTracking.crossed_minimum() |> Notifications.stock_low()

    :ok
  end

  defp broadcast_stock(item_uuid, change) do
    Events.broadcast_inventory_updated(item_uuid, change)
  rescue
    error -> Logger.warning("[Shop] stock change not broadcast: #{Exception.message(error)}")
  end

  defp give_back(order, issue, "receipt") do
    case StockTracking.post_return(order, issue) do
      {:ok, receipt} ->
        after_posting(receipt, :returned)

      {:ok, :already_posted, _receipt} ->
        :ok

      {:error, reason} ->
        if posted_twice?(reason), do: :ok, else: refused(order, issue, reason)
    end
  end

  defp give_back(order, issue, _notify), do: tell_refund(order, {:written_off, issued(issue)})

  # Two deliveries posting the return at once: the second loses to the unique
  # `external_ref` of the first, which is the return already done.
  defp posted_twice?(%Ecto.Changeset{errors: errors}),
    do: match?({_message, [{:constraint, :unique} | _]}, errors[:external_ref])

  defp posted_twice?(_reason), do: false

  defp refused(order, issue, reason) do
    Logger.warning(
      "[Shop] the return of refunded order #{order.order_number} was refused: #{inspect(reason)}"
    )

    tell_refund(order, {:written_off, issued(issue)})
  end

  defp issued(issue) do
    Enum.map(
      issue.lines,
      &%{name: StockTracking.line_name(&1), quantity: units(&1["issued_quantity"])}
    )
  end

  defp tell_refund(order, what) do
    once(order.uuid, @refund_told_key, &Notifications.order_refunded_stock(&1, what))
  end

  defp named(short, lines) do
    names = Map.new(lines, &{&1["item_uuid"], &1["name"]})

    Enum.map(short, fn line ->
      %{
        name: names[line.item_uuid],
        requested: units(line.requested),
        available: units(line.available)
      }
    end)
  end

  defp units(quantity),
    do: quantity |> Decimal.new() |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp flag(order_uuid, short) do
    once(order_uuid, @flagged_key, &Notifications.order_stock_short(&1, short))
  end

  # Tells once per order and mark: the mark is written on the locked order in
  # the transaction that creates the notification, so a redelivery that finds
  # it tells nobody, and a failed notification leaves no mark behind.
  defp once(order_uuid, mark, tell) do
    {:ok, :ok} =
      repo().transaction(fn ->
        order =
          repo().one!(from(o in Billing.Order, where: o.uuid == ^order_uuid, lock: "FOR UPDATE"))

        if order.metadata[mark] != true do
          :ok = tell.(order)

          repo().update_all(from(o in Billing.Order, where: o.uuid == ^order_uuid),
            set: [metadata: Map.put(order.metadata, mark, true)]
          )
        end

        :ok
      end)

    :ok
  end
end
