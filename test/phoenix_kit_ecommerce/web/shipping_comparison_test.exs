defmodule PhoenixKitEcommerce.Web.ShippingComparisonTest do
  @moduledoc """
  The rules of the comparison list of shipping methods on plain data: the
  price a row shows, the groups and their tabs, the sort orders, the
  "Cheapest" badge and when an order is worked out again.
  """

  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Web.ShippingComparison, as: C

  @today ~D[2026-12-11]

  # -- the price a row shows ---------------------------------------------

  describe "row_price/2" do
    test "pay on delivery shows no price, whatever else it carries" do
      assert C.row_price(presented(pay_on_delivery?: true, free?: true), {:ok, est("1")}) ==
               :none
    end

    test "a free method is free" do
      assert C.row_price(presented(free?: true, quote_status: :missing), :loading) == :free
    end

    test "an unpriced method shows its estimate, a skeleton or nothing" do
      for status <- [:needs_destination, :missing, :stale] do
        p = presented(quote_status: status)
        assert C.row_price(p, {:ok, est("2.20")}) == {:amount, Decimal.new("2.20")}
        assert C.row_price(p, :loading) == :loading
        assert C.row_price(p, :none) == :none
        assert C.row_price(p, :unavailable) == :none
        assert C.row_price(p, nil) == :none
      end
    end

    test "an unavailable method has no price" do
      assert C.row_price(presented(quote_status: :unavailable, price: d("3")), nil) == :none
    end

    test "a method with its own price shows it, an estimate notwithstanding" do
      assert C.row_price(presented(quote_status: :ok, price: d("4.10")), {:ok, est("1")}) ==
               {:amount, d("4.10")}

      assert C.row_price(presented(quote_status: :not_needed, price: d("3")), :loading) ==
               {:amount, d("3")}

      assert C.row_price(presented(quote_status: :not_needed, price: nil), nil) == :none
    end
  end

  # -- delivery time -----------------------------------------------------

  describe "eta/3 and eta_days/2" do
    test "the cart's own quote, then the estimate, then the method's days" do
      quote_eta = %{min_days: 1, max_days: 2, date: nil}
      estimate_eta = %{min_days: 3, max_days: 4, date: nil}
      method = %{estimated_days_min: 5, estimated_days_max: 6}
      own = presented(quote_status: :ok, estimate: %{eta: quote_eta})

      assert C.eta(own, {:ok, est("1", estimate_eta)}, method) == quote_eta

      assert C.eta(presented(), {:ok, est("1", estimate_eta)}, method) == estimate_eta
      assert C.eta(presented(), :loading, method) == %{min_days: 5, max_days: 6, date: nil}

      assert C.eta(presented(), nil, %{estimated_days_min: nil, estimated_days_max: nil}) ==
               nil
    end

    test "days: a range, one end, a date, nothing" do
      assert C.eta_days(%{min_days: 1, max_days: 3}, @today) == {3, 1}
      assert C.eta_days(%{min_days: 2, max_days: nil}, @today) == {2, 2}
      assert C.eta_days(%{"min_days" => nil, "max_days" => "4"}, @today) == {4, 4}
      assert C.eta_days(%{date: ~D[2026-12-14]}, @today) == {3, 3}
      assert C.eta_days(%{date: ~D[2026-12-01]}, @today) == {0, 0}
      assert C.eta_days(%{min_days: nil, max_days: nil}, @today) == nil
      assert C.eta_days(nil, @today) == nil
    end
  end

  # -- groups and tabs ---------------------------------------------------

  describe "group/1" do
    test "pickup points, then courier, then the rest; empty groups left out" do
      rows = [
        row("a", kind: :none),
        row("b", kind: :address),
        row("c", kind: :pickup_point),
        row("d", kind: :address),
        row("e", kind: :unknown)
      ]

      assert [{:pickup_point, [c]}, {:address, [b, d]}, {:none, [a, e]}] = C.group(rows)
      assert {c.uuid, b.uuid, d.uuid, a.uuid, e.uuid} == {"c", "b", "d", "a", "e"}

      assert [{:address, _}] = C.group([row("x", kind: :address)])
    end
  end

  describe "summary/1" do
    test "the count and the lowest known price" do
      rows = [
        row("a", price: {:amount, d("2.40")}),
        row("b", price: :loading),
        row("c", price: {:amount, d("2.20")}),
        row("d", price: :none)
      ]

      assert C.summary(rows) == %{count: 4, from: d("2.20")}
    end

    test "a free row is the lowest; no price known is nil" do
      assert C.summary([row("a", price: {:amount, d("1")}), row("b", price: :free)]).from ==
               :free

      assert C.summary([row("a", price: :loading), row("b", price: :none)]).from == nil
    end
  end

  describe "active_tab/3" do
    setup do
      groups = C.group([row("p", kind: :pickup_point), row("c", kind: :address)])
      {:ok, groups: groups}
    end

    test "the tab the shopper chose", %{groups: groups} do
      assert C.active_tab(groups, :address, "p") == :address
    end

    test "else the tab of the selected method, else the first", %{groups: groups} do
      assert C.active_tab(groups, nil, "c") == :address
      assert C.active_tab(groups, nil, nil) == :pickup_point
      assert C.active_tab(groups, nil, "gone") == :pickup_point
    end

    test "a chosen tab that has no rows any more is not kept", %{groups: groups} do
      assert C.active_tab(groups, :none, "c") == :address
    end
  end

  # -- sorting -----------------------------------------------------------

  describe "sort_rows/2" do
    test "recommended is the shop's order" do
      rows = [row("a", index: 0), row("b", index: 1), row("c", index: 2)]
      assert ids(C.sort_rows(Enum.reverse(rows), :recommended)) == ~w(a b c)
    end

    test "cheapest: known prices up, free as 0; ties and unpriced rows keep the shop's order" do
      rows = [
        row("loading", index: 0, price: :loading),
        row("dear", index: 1, price: {:amount, d("5")}),
        row("cheap1", index: 2, price: {:amount, d("2")}),
        row("none", index: 3, price: :none),
        row("cheap2", index: 4, price: {:amount, d("2.00")}),
        row("free", index: 5, price: :free)
      ]

      assert ids(C.sort_rows(rows, :cheapest)) == ~w(free cheap1 cheap2 dear loading none)
    end

    test "fastest: by the slowest day, then the earliest; rows without days last" do
      rows = [
        row("none", index: 0),
        row("slow", index: 1, days: {5, 2}),
        row("quick", index: 2, days: {2, 1}),
        row("tie", index: 3, days: {2, 2}),
        row("quick2", index: 4, days: {2, 1})
      ]

      assert ids(C.sort_rows(rows, :fastest)) == ~w(quick quick2 tie slow none)
    end
  end

  describe "fastest?/1" do
    test "only with two rows that know their delivery time" do
      refute C.fastest?([row("a", days: {1, 1}), row("b")])
      assert C.fastest?([row("a", days: {1, 1}), row("b", days: {3, 2}), row("c")])
    end
  end

  # -- the badge ---------------------------------------------------------

  describe "cheapest/1" do
    test "the lowest priced row, once nothing waits" do
      rows = [row("a", price: {:amount, d("3")}), row("b", price: {:amount, d("2.20")})]
      assert C.cheapest(rows) == ["b"]
      assert C.cheapest(rows ++ [row("c", price: :loading)]) == []
    end

    test "rows without a price do not count, and do not hold the badge back" do
      rows = [
        row("a", price: {:amount, d("3")}),
        row("b", price: {:amount, d("2")}),
        row("c", price: :none)
      ]

      assert C.cheapest(rows) == ["b"]
    end

    test "fewer than two priced rows: none" do
      assert C.cheapest([row("a", price: {:amount, d("3")}), row("b", price: :none)]) ==
               []

      assert C.cheapest([row("a", price: {:amount, d("3")})]) == []
    end

    test "tied for the lowest: all of them; all equal: none" do
      rows = [
        row("a", price: {:amount, d("2")}),
        row("b", price: {:amount, d("2.00")}),
        row("c", price: {:amount, d("3")})
      ]

      assert C.cheapest(rows) == ["a", "b"]

      assert C.cheapest([row("a", price: {:amount, d("2")}), row("b", price: {:amount, d("2")})]) ==
               []
    end

    test "a free row is the lowest: its FREE says it, no badge" do
      rows = [row("a", price: :free), row("b", price: {:amount, d("2")})]
      assert C.cheapest(rows) == []
    end
  end

  # -- when an order is worked out ---------------------------------------

  describe "next_order/3" do
    setup do
      rows = [
        row("a", index: 0, price: {:amount, d("5")}),
        row("b", index: 1, price: {:amount, d("2")})
      ]

      {:ok, rows: rows}
    end

    test "recommended keeps no order of its own", %{rows: rows} do
      assert C.next_order(rows, :recommended, ~w(b a)) == nil
    end

    test "nothing waits: the order is worked out again", %{rows: rows} do
      assert C.next_order(rows, :cheapest, ~w(a b)) == ~w(b a)
    end

    test "a row waits: the order shown is kept", %{rows: rows} do
      waiting = rows ++ [row("c", index: 2, price: :loading)]
      assert C.next_order(waiting, :cheapest, ~w(a b c)) == ~w(a b c)
    end

    test "a row waits and no order yet (the sort was just chosen): worked out now",
         %{rows: rows} do
      waiting = [row("c", index: 0, price: :loading) | rows]
      assert C.next_order(waiting, :cheapest, nil) == ~w(b a c)
    end

    test "the order is per group, the groups in tab order" do
      rows = [
        row("c1", index: 0, kind: :address, price: {:amount, d("9")}),
        row("p1", index: 1, kind: :pickup_point, price: {:amount, d("4")}),
        row("p2", index: 2, kind: :pickup_point, price: {:amount, d("3")}),
        row("c2", index: 3, kind: :address, price: {:amount, d("1")})
      ]

      assert C.next_order(rows, :cheapest, nil) == ~w(p2 p1 c2 c1)
    end
  end

  # -- the view ----------------------------------------------------------

  describe "view/3" do
    test "one kind: no tabs, every row shown, in the shop's order" do
      rows = [row("a", index: 0, kind: :address), row("b", index: 1, kind: :address)]
      view = C.view(rows, state(), nil)

      assert view.tabs == []
      assert view.active == nil
      assert Enum.map(view.rows, &{&1.uuid, &1.hidden?}) == [{"a", false}, {"b", false}]
      assert view.sortable?
    end

    test "one method: no sort control, no badge" do
      view = C.view([row("a", price: {:amount, d("2")})], state(), "a")
      refute view.sortable?
      assert view.tabs == []
      refute hd(view.rows).cheapest?
      assert hd(view.rows).selected?
    end

    test "two kinds: tabs with counts and prices; rows of the other tab hidden" do
      rows = [
        row("c", index: 0, kind: :address, price: {:amount, d("6")}),
        row("p1", index: 1, kind: :pickup_point, price: {:amount, d("2.40")}),
        row("p2", index: 2, kind: :pickup_point, price: {:amount, d("2.20")})
      ]

      view = C.view(rows, state(), "c")

      assert [
               %{kind: :pickup_point, slug: "pickup", count: 2, selected?: false} = pickup,
               %{kind: :address, slug: "courier", count: 1, selected?: true}
             ] = view.tabs

      assert pickup.from == d("2.20")
      assert view.active == :address

      assert Enum.map(view.rows, &{&1.uuid, &1.hidden?}) == [
               {"p1", true},
               {"p2", true},
               {"c", false}
             ]

      # The badge is worked out in the tab shown: one courier row has none.
      refute Enum.any?(view.rows, & &1.cheapest?)

      view = C.view(rows, %{state() | tab: :pickup_point}, "c")
      assert view.active == :pickup_point
      assert Enum.filter(view.rows, & &1.cheapest?) |> ids() == ["p2"]
    end

    test "rows follow the order kept, new rows after it" do
      rows = [row("a", index: 0), row("b", index: 1), row("c", index: 2)]
      view = C.view(rows, %{state() | sort: :cheapest, order: ~w(b a)}, nil)
      assert ids(view.rows) == ~w(b a c)
    end

    test "fastest is offered only when two rows know their delivery time" do
      assert C.view([row("a"), row("b", days: {1, 1})], state(), nil).sorts == [
               :recommended,
               :cheapest
             ]

      assert C.view([row("a", days: {2, 2}), row("b", days: {1, 1})], state(), nil).sorts == [
               :recommended,
               :cheapest,
               :fastest
             ]
    end

    test "a sort no longer offered reads as recommended" do
      rows = [row("a", index: 0), row("b", index: 1)]
      view = C.view(rows, %{state() | sort: :fastest, order: ~w(b a)}, nil)
      assert view.sort == :recommended
      assert ids(view.rows) == ~w(a b)
    end
  end

  # -- helpers -----------------------------------------------------------

  defp d(value), do: Decimal.new(value)

  defp est(price, eta \\ nil), do: %{price: d(price), estimate: %{eta: eta}}

  defp presented(opts \\ []) do
    Map.merge(
      %{
        price: d("7"),
        free?: false,
        pay_on_delivery?: false,
        quote_status: :missing,
        estimate: nil
      },
      Map.new(opts)
    )
  end

  defp row(uuid, opts \\ []) do
    %{
      uuid: uuid,
      method: %{uuid: uuid},
      index: Keyword.get(opts, :index, 0),
      kind: Keyword.get(opts, :kind, :address),
      price: Keyword.get(opts, :price, :none),
      eta: nil,
      days: Keyword.get(opts, :days)
    }
  end

  defp state, do: %{tab: nil, sort: :recommended, order: nil}

  defp ids(rows), do: Enum.map(rows, & &1.uuid)
end
