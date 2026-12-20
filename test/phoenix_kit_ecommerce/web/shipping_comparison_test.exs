defmodule PhoenixKitEcommerce.Web.ShippingComparisonTest do
  @moduledoc """
  The rules of the comparison list of shipping methods on plain data: the
  price a row shows, the groups and their tabs, the sort orders, the
  "Cheapest" badge and when an order is worked out again.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias PhoenixKitEcommerce.ShippingMethod
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.Components.ShippingMethodList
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

    test "the amount is the one the price cell shows, in every state" do
      prices = [d("4.10"), nil]
      estimates = [{:ok, est("2.20")}, :loading, :unavailable, :none, nil]

      statuses = [
        :needs_destination,
        :missing,
        :stale,
        :unavailable,
        :ok,
        :not_needed,
        :estimated
      ]

      for pod? <- [true, false],
          free? <- [true, false],
          status <- statuses,
          price <- prices,
          estimate <- estimates do
        shown =
          presented(pay_on_delivery?: pod?, free?: free?, quote_status: status, price: price)

        html =
          render_component(&ShippingDisplay.method_price/1,
            id: "cell",
            presented: shown,
            estimate: estimate,
            currency: "USD"
          )

        case_name = inspect({pod?, free?, status, price, estimate})
        cell = LazyHTML.from_fragment(html)
        text = &(cell |> LazyHTML.query(&1) |> LazyHTML.text() |> String.trim())
        present? = &(cell |> LazyHTML.query(&1) |> Enum.any?())

        case C.row_price(shown, estimate) do
          {:amount, amount} ->
            assert text.("#cell-amount, #cell-estimate") =~ Decimal.to_string(amount), case_name

          :free ->
            assert present?.("#cell-free"), case_name

          :loading ->
            assert present?.("#cell-loading"), case_name

          :none ->
            refute present?.("#cell-estimate, #cell-free, #cell-loading"), case_name
            # A method without a price shows "-" in its amount cell.
            assert text.("#cell-amount") in ["", "-"], case_name
        end
      end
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

  describe "eta/3 and eta_key/2" do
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

    test "an ETA that says nothing does not hide the next one" do
      method = %{estimated_days_min: 5, estimated_days_max: 6}
      days = %{min_days: 5, max_days: 6, date: nil}

      for empty <- [%{}, %{min_days: 0, max_days: nil, date: nil}, %{max_days: -1}] do
        own = presented(quote_status: :ok, estimate: %{eta: empty})
        assert C.eta(own, nil, method) == days, inspect(empty)
        assert C.eta(presented(), {:ok, est("1", empty)}, method) == days, inspect(empty)
      end
    end

    test "a bounded time: the slowest day, then the earliest" do
      assert C.eta_key(%{min_days: 1, max_days: 3}, @today) == {0, 3, 1}
      assert C.eta_key(%{min_days: 3, max_days: 1}, @today) == {0, 3, 1}
      assert C.eta_key(%{"min_days" => nil, "max_days" => "4"}, @today) == {0, 4, 0}
      assert C.eta_key(%{min_days: 0, max_days: 0}, @today) == {0, 0, 0}
      assert C.eta_key(%{date: ~D[2026-12-14]}, @today) == {0, 3, 3}
      assert C.eta_key(%{"date" => "2026-12-14"}, @today) == {0, 3, 3}
      assert C.eta_key(%{date: ~D[2026-12-01]}, @today) == {0, 0, 0}
    end

    test "only a lower bound is open-ended, never turned into a bound" do
      assert C.eta_key(%{min_days: 3, max_days: nil}, @today) == {1, 3, 3}
    end

    test "nothing known: none (a lower bound of 0 alone says nothing)" do
      assert C.eta_key(%{min_days: nil, max_days: nil}, @today) == nil
      assert C.eta_key(%{min_days: 0, max_days: nil}, @today) == nil
      assert C.eta_key(nil, @today) == nil
    end

    test "a negative bound is no bound, as in the text" do
      assert C.eta_key(%{min_days: nil, max_days: -1}, @today) == nil
      assert C.eta_key(%{min_days: -1, max_days: 2}, @today) == {0, 2, 0}
      assert C.eta_key(%{min_days: 3, max_days: -1}, @today) == {1, 3, 3}
    end
  end

  describe "rows/6" do
    test "one row per method, in the shop's order, from what the page holds" do
      methods = [
        %{uuid: "a", estimated_days_min: 2, estimated_days_max: nil},
        %{uuid: "b", estimated_days_min: 1, estimated_days_max: 2},
        %{uuid: "c", estimated_days_min: nil, estimated_days_max: nil}
      ]

      presented = %{
        "a" => presented(quote_status: :missing),
        "b" => presented(quote_status: :ok, price: d("3")),
        "c" => presented(pay_on_delivery?: true)
      }

      estimate_rows = %{"a" => :loading}
      estimates = %{"a" => %{answer: :loading, retries: 0}}
      kinds = %{"a" => :pickup_point, "b" => :address, "c" => :unknown}

      assert [a, b, c] = C.rows(methods, presented, estimate_rows, estimates, kinds, @today)

      assert %{index: 0, kind: :pickup_point, price: :loading, pending?: true} = a
      assert a.days == {1, 2, 2}
      assert %{index: 1, kind: :address, price: {:amount, _}, pending?: false} = b
      assert b.days == {0, 2, 1}
      assert %{index: 2, kind: :none, price: :none, pending?: false, days: nil} = c
    end

    test "a pickup method is in the pickup group, though it has no service" do
      pickup = %ShippingMethod{uuid: "p", metadata: %{"pickup" => true}}
      fixed = %ShippingMethod{uuid: "f", metadata: %{}}

      assert [%{kind: :pickup_point}, %{kind: :none}] =
               C.rows([pickup, fixed], %{}, %{}, %{}, %{"p" => :none, "f" => :none}, @today)
    end

    test "a method the page has not presented has no price" do
      assert [%{price: :none, presented: nil, eta: nil}] =
               C.rows([%{uuid: "x"}], %{}, %{}, %{}, %{}, @today)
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

    test "fastest: by the slowest day, then the earliest; open-ended after bounded; none last" do
      rows = [
        row("none", index: 0),
        row("slow", index: 1, days: {0, 5, 2}),
        row("quick", index: 2, days: {0, 2, 1}),
        row("open", index: 3, days: {1, 1, 1}),
        row("tie", index: 4, days: {0, 2, 2}),
        row("quick2", index: 5, days: {0, 2, 1})
      ]

      assert ids(C.sort_rows(rows, :fastest)) == ~w(quick quick2 tie slow open none)
    end
  end

  describe "fastest?/1" do
    test "only with two rows that know their delivery time" do
      refute C.fastest?([row("a", days: {0, 1, 1}), row("b")])
      assert C.fastest?([row("a", days: {0, 1, 1}), row("b", days: {0, 3, 2}), row("c")])
    end
  end

  # -- the badge ---------------------------------------------------------

  describe "cheapest/1" do
    test "the lowest priced row, once nothing is pending" do
      rows = [row("a", price: {:amount, d("3")}), row("b", price: {:amount, d("2.20")})]
      assert C.cheapest(rows) == ["b"]
      assert C.cheapest(rows ++ [row("c", price: :loading, pending?: true)]) == []
    end

    test "a row waiting for a retry or the cap's window holds the badge back" do
      rows = [row("a", price: {:amount, d("3")}), row("b", price: {:amount, d("2.20")})]
      # A `:limited` / `:capped` row shows "Calculated for your address" (no
      # amount) while it waits: pending, not final.
      assert C.cheapest(rows ++ [row("c", price: :none, pending?: true)]) == []
      assert C.cheapest(rows ++ [row("c", price: :none, pending?: false)]) == ["b"]
    end

    test "a paid-on-delivery row has no amount: never the badge, never counted" do
      rows = [row("a", price: {:amount, d("3")}), row("cod", price: :none)]
      assert C.cheapest(rows) == []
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
      assert C.next_order(rows, :recommended, %{address: ~w(b a)}) == nil
    end

    test "nothing pending: the order is worked out again", %{rows: rows} do
      assert C.next_order(rows, :cheapest, %{address: ~w(a b)}) == %{address: ~w(b a)}
    end

    test "a row pending: the order shown is kept", %{rows: rows} do
      waiting = rows ++ [row("c", index: 2, price: :loading, pending?: true)]
      assert C.next_order(waiting, :cheapest, %{address: ~w(a b c)}) == %{address: ~w(a b c)}
    end

    test "a row waiting for a retry is pending though it shows no skeleton", %{rows: rows} do
      waiting = rows ++ [row("c", index: 2, price: :none, pending?: true)]
      assert C.next_order(waiting, :cheapest, %{address: ~w(a b c)}) == %{address: ~w(a b c)}

      final = rows ++ [row("c", index: 2, price: :none)]
      assert C.next_order(final, :cheapest, %{address: ~w(a b c)}) == %{address: ~w(b a c)}
    end

    test "a row pending and no order yet (the sort was just chosen): worked out now",
         %{rows: rows} do
      waiting = [row("c", index: 0, price: :loading, pending?: true) | rows]
      assert C.next_order(waiting, :cheapest, nil) == %{address: ~w(b a c)}
    end

    test "the order is per group, and a group settles on its own" do
      rows = [
        row("c1", index: 0, kind: :address, price: {:amount, d("9")}),
        row("p1", index: 1, kind: :pickup_point, price: {:amount, d("4")}),
        row("p2", index: 2, kind: :pickup_point, price: {:amount, d("3")}),
        row("c2", index: 3, kind: :address, price: {:amount, d("1")})
      ]

      assert C.next_order(rows, :cheapest, nil) == %{
               pickup_point: ~w(p2 p1),
               address: ~w(c2 c1)
             }

      # A courier row still asked does not hold the pickup group back.
      waiting = rows ++ [row("c3", index: 4, kind: :address, price: :loading, pending?: true)]
      kept = %{pickup_point: ~w(p1 p2), address: ~w(c1 c2)}

      assert C.next_order(waiting, :cheapest, kept) == %{
               pickup_point: ~w(p2 p1),
               address: ~w(c1 c2)
             }
    end
  end

  # -- the page's events -------------------------------------------------

  describe "select_tab/2 and select_sort/2" do
    setup do
      methods = [
        %{uuid: "p", estimated_days_min: nil, estimated_days_max: nil},
        %{uuid: "c", estimated_days_min: nil, estimated_days_max: nil}
      ]

      socket =
        %Phoenix.LiveView.Socket{
          assigns: %{
            __changed__: %{},
            cart: %{shipping_method_uuid: "c"},
            shipping_presented: %{
              "p" => presented(quote_status: :ok, price: d("2")),
              "c" => presented(quote_status: :ok, price: d("5"))
            },
            shipping_city: %{kinds: %{"p" => :pickup_point, "c" => :address}}
          }
        }
        |> C.assign_comparison(methods)

      {:ok, socket: socket}
    end

    test "a tab payload switches the tab shown; anything else changes nothing", %{
      socket: socket
    } do
      assert view(socket).active == :address

      switched = C.select_tab(socket, %{"tab" => "pickup"})
      assert view(switched).active == :pickup_point
      assert C.select_tab(switched, %{"tab" => "nope"}) == switched
      assert C.select_tab(switched, %{"tab" => 1}) == switched
      assert C.select_tab(switched, %{}) == switched
    end

    test "a sort payload sorts; anything else changes nothing", %{socket: socket} do
      sorted =
        socket |> C.select_tab(%{"tab" => "pickup"}) |> C.select_sort(%{"sort" => "cheapest"})

      assert view(sorted).sort == :cheapest
      assert sorted.assigns.shipping_comparison.order == %{pickup_point: ~w(p), address: ~w(c)}
      assert C.select_sort(sorted, %{"sort" => "dearest"}) == sorted
      assert C.select_sort(sorted, %{}) == sorted
    end

    test "the selected method moving to another kind shows its tab again", %{socket: socket} do
      looked = C.select_tab(socket, %{"tab" => "pickup"})
      assert view(looked).active == :pickup_point

      # Nothing changed for the selected method: the shopper's tab stays.
      assert looked |> C.refresh() |> view() |> Map.fetch!(:active) == :pickup_point

      # The selected courier method's service now delivers to nothing the
      # shopper gives: it moves to "Other", and that tab is shown.
      moved =
        Phoenix.Component.assign(looked, :shipping_city, %{
          kinds: %{"p" => :pickup_point, "c" => :none}
        })
        |> C.refresh()

      assert view(moved).active == :none
    end

    test "another method selected shows its tab", %{socket: socket} do
      looked = C.select_tab(socket, %{"tab" => "courier"})

      chosen =
        looked
        |> Phoenix.Component.assign(:cart, %{shipping_method_uuid: "p"})
        |> C.refresh()

      assert view(chosen).active == :pickup_point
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

    test "the selected row in a hidden tab is the choice; shown, it is not" do
      rows = [row("p", index: 0, kind: :pickup_point), row("c", index: 1, kind: :address)]

      assert C.view(rows, %{state() | tab: :address}, "p").choice.uuid == "p"
      assert C.view(rows, %{state() | tab: :pickup_point}, "p").choice == nil
      assert C.view(rows, %{state() | tab: :address}, nil).choice == nil
      assert C.view([row("a"), row("b")], state(), "a").choice == nil
    end

    test "the status of the live region: pending, then ready once an estimate came, else nothing" do
      assert C.view([row("a", pending?: true, estimate: :loading)], state(), nil).status ==
               :pending

      for answer <- [{:ok, est("1")}, :unavailable] do
        rows = [row("a", estimate: answer), row("b", estimate: :none)]
        assert C.view(rows, state(), nil).status == :ready, inspect(answer)
      end

      # Every estimate failed or was limited: nothing was updated.
      assert C.view([row("a", estimate: :none), row("b", estimate: :none)], state(), nil).status ==
               nil

      assert C.view([row("a")], state(), nil).status == nil
    end

    test "no methods: nothing to show, no controls" do
      view = C.view([], state(), nil)
      assert %{tabs: [], active: nil, rows: [], choice: nil, sortable?: false} = view

      html =
        render_component(&ShippingMethodList.method_list/1,
          id: "x",
          comparison: %{view: view},
          currency: "USD",
          select_event: "pick",
          radio_name: "r"
        )

      document = LazyHTML.from_fragment(html)
      present? = &(document |> LazyHTML.query(&1) |> Enum.any?())

      assert present?.("#x-shipping-method-list")
      refute present?.("#x-shipping-controls")
      refute present?.("[id^='x-shipping-row-']")
      refute present?.("#x-shipping-choice")
    end

    test "rows follow the order kept, new rows after it" do
      rows = [row("a", index: 0), row("b", index: 1), row("c", index: 2)]
      view = C.view(rows, %{state() | sort: :cheapest, order: %{address: ~w(b a)}}, nil)
      assert ids(view.rows) == ~w(b a c)
    end

    test "fastest is offered only when two rows know their delivery time" do
      assert C.view([row("a"), row("b", days: {0, 1, 1})], state(), nil).sorts == [
               :recommended,
               :cheapest
             ]

      assert C.view([row("a", days: {0, 2, 2}), row("b", days: {0, 1, 1})], state(), nil).sorts ==
               [
                 :recommended,
                 :cheapest,
                 :fastest
               ]
    end

    test "fastest follows the group shown: two of its own rows must know their time" do
      rows = [
        row("p1", index: 0, kind: :pickup_point, days: {0, 2, 2}),
        row("p2", index: 1, kind: :pickup_point, days: {0, 1, 1}),
        row("c1", index: 2, kind: :address, days: {0, 3, 3}),
        row("c2", index: 3, kind: :address)
      ]

      state = %{state() | sort: :fastest}

      courier = C.view(rows, %{state | tab: :address}, nil)
      assert courier.sorts == [:recommended, :cheapest]
      assert courier.sort == :recommended

      pickup = C.view(rows, %{state | tab: :pickup_point}, nil)
      assert pickup.sorts == [:recommended, :cheapest, :fastest]
      assert pickup.sort == :fastest
    end

    test "a sort no longer offered reads as recommended" do
      rows = [row("a", index: 0), row("b", index: 1)]
      view = C.view(rows, %{state() | sort: :fastest, order: %{address: ~w(b a)}}, nil)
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
      pending?: Keyword.get(opts, :pending?, false),
      estimate: Keyword.get(opts, :estimate),
      eta: nil,
      days: Keyword.get(opts, :days)
    }
  end

  defp view(socket), do: socket.assigns.shipping_comparison.view

  defp state, do: %{tab: nil, sort: :recommended, order: nil, refused: 0}

  defp ids(rows), do: Enum.map(rows, & &1.uuid)
end
