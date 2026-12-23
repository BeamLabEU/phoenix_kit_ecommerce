defmodule PhoenixKitEcommerce.OrderFixtures do
  @moduledoc """
  Orders shaped the way checkout writes them, for the tests of the order tools
  and of the order export: product and shipping lines, the shipping and
  payment facts in `metadata`, the buyer in `billing_snapshot`.
  """

  import Ecto.Query, only: [from: 2]

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce.DataCase
  alias PhoenixKitEcommerce.Test.Repo

  @doc """
  A pending order. `attrs` (string keys) override the defaults; `metadata` is
  merged into the default metadata rather than replacing it.
  """
  def order!(attrs \\ %{}) do
    n = System.unique_integer([:positive])
    {metadata, attrs} = Map.pop(attrs, "metadata", %{})

    defaults = %{
      "status" => "pending",
      "currency" => "UAH",
      "subtotal" => Decimal.new("900.00"),
      "discount_amount" => Decimal.new("0"),
      "tax_amount" => Decimal.new("0"),
      "total" => Decimal.new("942.50"),
      "notes" => "ring twice",
      "internal_notes" => "internal only #{n}",
      "billing_snapshot" => %{
        "type" => "individual",
        "first_name" => "Ivan",
        "last_name" => "Petrenko",
        "phone" => "+380000000000",
        "email" => "buyer#{n}@example.com",
        "country" => "UA",
        "city" => "Kyiv",
        "postal_code" => "01001",
        "address_line1" => "1 Test St"
      },
      "line_items" => [
        %{
          "name" => "Product",
          "quantity" => 2,
          "unit_price" => "450.00",
          "total" => "900.00",
          "sku" => "4820000000000",
          "type" => "product"
        }
      ],
      "metadata" =>
        Map.merge(%{"source" => "shop_checkout", "session_id" => "sess-#{n}"}, metadata)
    }

    {:ok, order} = Billing.create_order(DataCase.fixture_user(), Map.merge(defaults, attrs))
    order
  end

  @doc "A shipping line of `amount`."
  def shipping_line(amount \\ "42.50") do
    %{
      "name" => "Shipping: Courier",
      "quantity" => 1,
      "unit_price" => amount,
      "total" => amount,
      "type" => "shipping",
      "pay_on_delivery" => false
    }
  end

  @doc "Sets `updated_at` without going through a changeset."
  def touch!(order, %DateTime{} = updated_at) do
    Repo.update_all(from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid),
      set: [updated_at: DateTime.truncate(updated_at, :second)]
    )

    Billing.get_order(order.uuid)
  end

  @doc """
  The row locks `fun` takes on invoices and orders in this process, in order:
  `:invoices` or `:order` for each statement that locks (`FOR ...`) or writes.
  """
  def locks_taken(fun) do
    id = {__MODULE__, make_ref()}
    test = self()

    :telemetry.attach(
      id,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, meta, _config -> note_lock(test, id, meta) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    drain_locks(id, [])
  end

  defp note_lock(test, id, %{source: source, query: query}) do
    table = %{"phoenix_kit_invoices" => :invoices, "phoenix_kit_orders" => :order}[source]

    if table && self() == test && query =~ ~r/\AUPDATE| FOR (NO KEY )?(UPDATE|SHARE)/,
      do: send(test, {id, table})
  end

  defp drain_locks(id, locks) do
    receive do
      {^id, table} -> drain_locks(id, [table | locks])
    after
      0 -> Enum.reverse(locks)
    end
  end

  @doc """
  Runs `fun`, making an invoice for `order` just after its invoices are locked,
  the first `times` times they are: what one made meanwhile looks like. A claim
  that starts over rolls it back. Returns `fun`'s result and the number of
  times the invoices were locked. Only the shop's own locks are meant to be
  counted: stand billing's function down.
  """
  def invoiced_after_lock(order, times, fun) do
    id = {__MODULE__, make_ref()}
    test = self()
    locked = :counters.new(1, [])

    :telemetry.attach(
      id,
      [:phoenix_kit_ecommerce, :test, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and invoice_lock?(meta) and !Process.get(id),
          do: invoice_on_lock(order, times, locked, id)
      end,
      nil
    )

    try do
      result = fun.()
      {result, :counters.get(locked, 1)}
    after
      :telemetry.detach(id)
    end
  end

  defp invoice_lock?(%{source: "phoenix_kit_invoices", query: query}), do: query =~ " FOR UPDATE"
  defp invoice_lock?(_meta), do: false

  defp invoice_on_lock(order, times, locked, guard) do
    :counters.add(locked, 1, 1)
    if :counters.get(locked, 1) <= times, do: invoice!(order, guard)
  end

  # `guard`: making an invoice runs queries of its own.
  defp invoice!(order, guard) do
    Process.put(guard, true)
    {:ok, _invoice} = order.uuid |> Billing.get_order() |> Billing.create_invoice_from_order()
    Process.delete(guard)
  end
end
