defmodule PhoenixKitEcommerce.Web.ShippingComparison do
  @moduledoc """
  The list of shipping methods as a comparison, shared by the checkout's
  shipping step and the cart page (rendered by
  `PhoenixKitEcommerce.Web.Components.ShippingMethodList`).

  A row is a method, shown with its service in effect (the shopper's choice
  for the selected method, the default of any other) and grouped by what that
  service delivers to: pickup points, an address ("Courier"), or nothing the
  shopper gives ("Other": a fixed price, free shipping; also a carrier method
  whose service could not be looked up, until it can). The kinds come from
  `Web.ShippingCity`, which looks every listed method's service up anyway,
  with one exception made here: a pickup method (`ShippingMethod.pickup?/1`,
  the buyer collects the order) is in the pickup group, beside the carriers'
  pickup points, though it has no service. `ShippingCity` keeps it at
  `:none`, so a pickup alone shows no "Deliver to" field.

    * **Groups as tabs.** A group per kind that has rows; with two or more
      groups each is a toggle button above the list showing its count and
      its lowest known price, and only the rows of the active group are shown.
      The active group is the one the shopper chose, else the selected
      method's, else the first; when the selected method or its kind changes
      (another method, another service in the picker), its group becomes the
      active one again. The other groups' rows stay in the page, hidden, so a
      switch changes nothing in the cart, keeps the selection (and the open
      destination picker) and asks no carrier. While the selected row is in a
      hidden group, a line above the list names it, with its price and a
      button to its group.
    * **Sort.** `:recommended` (the shop's order, the default), `:cheapest`
      (known prices up, a free method as 0; rows the price cell shows no
      amount for - waiting, "Calculated for your address", not available,
      paid on delivery - after them; ties keep the shop's order),
      `:fastest` (offered only when at least two rows of the group shown
      know their delivery time: the carrier's ETA, else the method's estimated days; by the
      slowest day, then the earliest; an open-ended time, "at least N days", after
      every bounded one; rows without one last). Per group, kept for the
      page's life, never stored on the cart.
    * **Settled.** A group is settled when none of its rows is pending
      (`Web.ShippingEstimates.pending?/2`: waiting for a wave, asked, waiting
      for the cap's window or for a retry after a rate limit). Both rules
      below look at the group alone (the visible tab; the whole list when
      there is one group), so a hidden group that is still asked never holds
      the visible one back.
    * **When rows move.** A group's order under a sort other than
      `:recommended` is worked out when the sort is chosen and on every update
      while the group is settled; while it is not, the order shown is kept
      (rows new to it go after). So rows move once, when their group's
      estimates are final, never per answer and never per retry.
    * **"Cheapest".** In the visible group, once it is settled, on the row
      with the lowest amount when that amount is below another row's. Every
      row tied for it gets the badge; when the lowest is a free method its
      FREE says it, and no row gets one. A paid-on-delivery row has no amount
      (the buyer pays the carrier later), so it is never "Cheapest" and does
      not count.

  The prices are those of the price cell (`ShippingDisplay.price_state/2`),
  so the list never names a price the cell does not show.

  The state is the `:shipping_comparison` assign: `%{methods, tab, sort,
  order, selected, refused, view}` (`refused`: how many choices of method
  the page refused so far). Tab and sort events change nothing else and ask
  nothing.
  """

  import Phoenix.Component, only: [assign: 3]

  alias PhoenixKitEcommerce.ShippingMethod
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.ShippingEstimates

  @tabs [pickup_point: "pickup", address: "courier", none: "other"]
  @sorts [recommended: "recommended", cheapest: "cheapest", fastest: "fastest"]

  @type kind :: :pickup_point | :address | :none
  @type sort :: :recommended | :cheapest | :fastest
  @type price :: {:amount, Decimal.t()} | :free | :loading | :none

  # -- the page ----------------------------------------------------------

  @doc """
  Brings the comparison up to date for the `methods` the page lists (`[]`
  when it lists none), reading the page's `:cart`, `:shipping_presented`,
  `:shipping_estimate_rows`, `:shipping_estimates` and `:shipping_city`.
  Call it after those.
  """
  @spec assign_comparison(Phoenix.LiveView.Socket.t(), [map()]) :: Phoenix.LiveView.Socket.t()
  def assign_comparison(socket, methods) do
    socket
    |> assign(:shipping_comparison, %{state(socket) | methods: methods})
    |> refresh()
  end

  @doc "Works the comparison out again for the methods it holds (after an estimate arrived)."
  @spec refresh(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh(socket) do
    state = state(socket)
    assigns = socket.assigns
    selected = assigns.cart.shipping_method_uuid

    rows =
      rows(
        state.methods,
        Map.get(assigns, :shipping_presented, %{}),
        Map.get(assigns, :shipping_estimate_rows, %{}),
        Map.get(assigns, :shipping_estimates, %{}),
        kinds(assigns),
        Date.utc_today()
      )

    # The selected method, or the kind it is shown with, changed: its group
    # is shown again, whatever group the shopper looked at before.
    selected_key = {selected, Enum.find_value(rows, &(&1.uuid == selected && &1.kind))}
    tab = if selected_key == state.selected, do: state.tab
    order = next_order(rows, effective_sort(state.sort, rows), state.order)
    state = %{state | tab: tab, order: order, selected: selected_key}

    assign(socket, :shipping_comparison, %{state | view: view(rows, state, selected)})
  end

  @doc ~s[Takes `"shipping_tab"` (`%{"tab" => slug}`); anything else changes nothing.]
  @spec select_tab(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def select_tab(socket, %{"tab" => slug}) do
    case List.keyfind(@tabs, slug, 1) do
      {kind, _slug} -> socket |> put_state(tab: kind) |> refresh()
      nil -> socket
    end
  end

  def select_tab(socket, _params), do: socket

  @doc ~s[Takes `"shipping_sort"` (`%{"sort" => name}`); anything else changes nothing.]
  @spec select_sort(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def select_sort(socket, %{"sort" => name}) do
    case List.keyfind(@sorts, name, 1) do
      {sort, _name} -> socket |> put_state(sort: sort, order: nil) |> refresh()
      nil -> socket
    end
  end

  def select_sort(socket, _params), do: socket

  @doc """
  After a choice of method the page refused (no longer listed, not saved):
  the radios are rendered anew (their `data-choice` changes), so the
  browser's checked radio follows the selection again even when nothing
  else on the page changed. Nothing is asked or written.
  """
  @spec refused_choice(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refused_choice(socket) do
    socket |> put_state(refused: state(socket).refused + 1) |> refresh()
  end

  @doc "The value of `phx-value-tab` of a group's button."
  @spec tab_slug(kind()) :: String.t()
  def tab_slug(kind), do: Keyword.fetch!(@tabs, kind)

  @doc "The value of `phx-value-sort` of a sort."
  @spec sort_name(sort()) :: String.t()
  def sort_name(sort), do: Keyword.fetch!(@sorts, sort)

  defp state(socket) do
    Map.get(socket.assigns, :shipping_comparison) ||
      %{
        methods: [],
        tab: nil,
        sort: :recommended,
        order: nil,
        selected: nil,
        refused: 0,
        view: nil
      }
  end

  defp put_state(socket, changes) do
    assign(socket, :shipping_comparison, Map.merge(state(socket), Map.new(changes)))
  end

  defp kinds(%{shipping_city: %{kinds: kinds}}) when is_map(kinds), do: kinds
  defp kinds(_assigns), do: %{}

  # -- rows --------------------------------------------------------------

  @doc false
  # The rows of `methods` (in the shop's order): `%{uuid, method, index,
  # kind, presented, estimate, price, pending?, eta, days}`; `estimates` is
  # the page's raw `:shipping_estimates`.
  @spec rows([map()], map(), map(), map(), map(), Date.t()) :: [map()]
  def rows(methods, presented, estimate_rows, estimates, kinds, today) do
    methods
    |> Enum.with_index()
    |> Enum.map(fn {method, index} ->
      shown = Map.get(presented, method.uuid)
      estimate = Map.get(estimate_rows, method.uuid)
      eta = shown && eta(shown, estimate, method)

      %{
        uuid: method.uuid,
        method: method,
        index: index,
        kind: row_kind(method, kinds),
        presented: shown,
        estimate: estimate,
        price: if(shown, do: row_price(shown, estimate), else: :none),
        pending?: ShippingEstimates.pending?(estimates, method.uuid),
        eta: eta,
        days: eta_key(eta, today)
      }
    end)
  end

  @doc false
  # The amount the price cell shows (`ShippingDisplay.price_state/2`): an
  # amount (a price or an estimate), `:free`, `:loading`, or `:none` (no
  # amount: paid on delivery, not available, "Calculated for your address").
  @spec row_price(map(), term()) :: price()
  def row_price(presented, estimate) do
    case ShippingDisplay.price_state(presented, estimate) do
      {shown, %Decimal{} = amount} when shown in [:estimate, :amount] -> {:amount, amount}
      :free -> :free
      :loading -> :loading
      _no_amount -> :none
    end
  end

  @doc false
  # The delivery time of a row: the ETA of the cart's own quote, else of the
  # estimate, else the method's estimated days, the first that says
  # something (`ShippingDisplay.eta_bounds/1`); `nil` without any.
  @spec eta(map(), term(), map()) :: map() | nil
  def eta(presented, estimate, method) do
    Enum.find(
      [quote_eta(presented), estimate_eta(estimate), method_eta(method)],
      &ShippingDisplay.eta_bounds/1
    )
  end

  defp quote_eta(%{estimate: %{eta: eta}}) when is_map(eta), do: eta
  defp quote_eta(_presented), do: nil

  defp estimate_eta({:ok, presented}), do: quote_eta(presented)
  defp estimate_eta(_estimate), do: nil

  defp method_eta(%{estimated_days_min: min, estimated_days_max: max})
       when is_integer(min) or is_integer(max),
       do: %{min_days: min, max_days: max, date: nil}

  defp method_eta(_method), do: nil

  @doc false
  # How a delivery time sorts, the same reading as `ShippingDisplay.eta_text/1`
  # (`ShippingDisplay.eta_bounds/1`): `{0, slowest, earliest}` for a bounded
  # time (a date counts from `today`; "up to N days" is `{0, N, 0}`),
  # `{1, N, N}` for an open-ended "at least N days", `nil` for none.
  @spec eta_key(term(), Date.t()) :: {0 | 1, non_neg_integer(), non_neg_integer()} | nil
  def eta_key(eta, today) do
    case ShippingDisplay.eta_bounds(eta) do
      {:date, date} -> {0, max(Date.diff(date, today), 0), max(Date.diff(date, today), 0)}
      {:days, min, nil} -> {1, min, min}
      {:days, min, max} -> {0, max, min || 0}
      nil -> nil
    end
  end

  defp row_kind(method, kinds) do
    if ShippingMethod.pickup?(method),
      do: :pickup_point,
      else: tab_kind(Map.get(kinds, method.uuid))
  end

  defp tab_kind(kind) when kind in [:pickup_point, :address], do: kind
  defp tab_kind(_none_or_unknown), do: :none

  # -- groups ------------------------------------------------------------

  @doc false
  # The rows by kind, in tab order (pickup points, courier, other); no empty group.
  @spec group([map()]) :: [{kind(), [map()]}]
  def group(rows) do
    by_kind = Enum.group_by(rows, &tab_kind(&1.kind))

    for {kind, _slug} <- @tabs, kind_rows = Map.get(by_kind, kind), do: {kind, kind_rows}
  end

  @doc false
  # The count of rows and their lowest known amount (`:free`, a `Decimal` or `nil`).
  @spec summary([map()]) :: %{count: non_neg_integer(), from: :free | Decimal.t() | nil}
  def summary(rows) do
    from =
      rows
      |> Enum.filter(&priced?/1)
      |> Enum.min_by(&amount/1, Decimal, fn -> nil end)
      |> case do
        nil -> nil
        %{price: :free} -> :free
        %{price: {:amount, amount}} -> amount
      end

    %{count: length(rows), from: from}
  end

  @doc false
  # The group shown: the shopper's choice, else the selected method's, else the first.
  @spec active_tab([{kind(), [map()]}], kind() | nil, String.t() | nil) :: kind() | nil
  def active_tab(groups, chosen, selected) do
    kinds = Enum.map(groups, &elem(&1, 0))

    selected_kind =
      Enum.find_value(groups, fn {kind, rows} ->
        if Enum.any?(rows, &(&1.uuid == selected)), do: kind
      end)

    cond do
      chosen in kinds -> chosen
      selected_kind -> selected_kind
      true -> List.first(kinds)
    end
  end

  # -- sort --------------------------------------------------------------

  @doc false
  # The rows in the order of `sort` (see the moduledoc).
  @spec sort_rows([map()], sort()) :: [map()]
  def sort_rows(rows, :recommended), do: Enum.sort_by(rows, & &1.index)

  def sort_rows(rows, :cheapest) do
    {priced, rest} = Enum.split_with(rows, &priced?/1)

    Enum.sort_by(priced, &{amount(&1), &1.index}, &sort_key_lte/2) ++
      sort_rows(rest, :recommended)
  end

  def sort_rows(rows, :fastest) do
    {timed, rest} = Enum.split_with(rows, & &1.days)
    Enum.sort_by(timed, &{&1.days, &1.index}) ++ sort_rows(rest, :recommended)
  end

  defp sort_key_lte({a, index_a}, {b, index_b}) do
    case Decimal.compare(a, b) do
      :lt -> true
      :gt -> false
      :eq -> index_a <= index_b
    end
  end

  @doc false
  # Whether at least two rows know their delivery time (`:fastest` is offered
  # for the group shown).
  @spec fastest?([map()]) :: boolean()
  def fastest?(rows), do: Enum.count(rows, & &1.days) >= 2

  defp effective_sort(:fastest, rows), do: if(fastest?(rows), do: :fastest, else: :recommended)
  defp effective_sort(sort, _rows), do: sort

  @doc false
  # The order to keep for `sort`, per group (`%{kind => [uuid]}`): `nil` for
  # `:recommended`; a group's order is worked out from its rows when it is
  # settled or has no `previous` order, else kept.
  @spec next_order([map()], sort(), map() | nil) :: map() | nil
  def next_order(_rows, :recommended, _previous), do: nil

  def next_order(rows, sort, previous) do
    previous = previous || %{}

    Map.new(group(rows), fn {kind, kind_rows} ->
      {kind, group_order(kind_rows, sort, Map.get(previous, kind))}
    end)
  end

  defp group_order(rows, sort, kept) when is_list(kept) do
    if settled?(rows), do: uuids(sort_rows(rows, sort)), else: kept
  end

  defp group_order(rows, sort, nil), do: uuids(sort_rows(rows, sort))

  defp uuids(rows), do: Enum.map(rows, & &1.uuid)

  defp settled?(rows), do: not Enum.any?(rows, & &1.pending?)

  # -- the badge ---------------------------------------------------------

  @doc false
  # The uuids of the rows of a group that get the "Cheapest" badge (see the
  # moduledoc).
  @spec cheapest([map()]) :: [String.t()]
  def cheapest(rows) do
    priced = Enum.filter(rows, &priced?/1)

    with true <- settled?(rows),
         [_ | _] <- priced,
         lowest = priced |> Enum.map(&amount/1) |> Enum.min(Decimal),
         true <- Enum.any?(priced, &(Decimal.compare(amount(&1), lowest) == :gt)),
         winners = Enum.filter(priced, &Decimal.equal?(amount(&1), lowest)),
         false <- Enum.any?(winners, &(&1.price == :free)) do
      Enum.map(winners, & &1.uuid)
    else
      _no_badge -> []
    end
  end

  defp priced?(%{price: {:amount, _amount}}), do: true
  defp priced?(%{price: :free}), do: true
  defp priced?(_row), do: false

  defp amount(%{price: {:amount, amount}}), do: amount
  defp amount(%{price: :free}), do: Decimal.new(0)

  # -- the view ----------------------------------------------------------

  @doc false
  # What the list renders: `%{tabs, active, sort, sorts, sortable?, rows,
  # choice, status, refused}` (`refused`: how many choices were refused, see
  # `refused_choice/1`). `tabs` is `[]` with fewer than two groups (then `active`
  # is `nil` and every row is shown); each row gets `hidden?`, `selected?` and
  # `cheapest?`; `choice` is the selected row while it is hidden; `status` is
  # `:pending` while any row is pending, `:ready` once final with at least one
  # estimate answered (a price or "not available"), else `nil`.
  @spec view([map()], map(), String.t() | nil) :: map()
  def view(rows, state, selected) do
    groups = group(rows)
    tabbed? = length(groups) >= 2
    active = if tabbed?, do: active_tab(groups, state.tab, selected)
    shown = if tabbed?, do: Enum.filter(rows, &(tab_kind(&1.kind) == active)), else: rows
    sort = effective_sort(state.sort, shown)
    badges = cheapest(shown)

    tabs =
      for {kind, kind_rows} <- groups, tabbed? do
        kind_rows
        |> summary()
        |> Map.merge(%{
          kind: kind,
          slug: tab_slug(kind),
          selected?: Enum.any?(kind_rows, &(&1.uuid == selected))
        })
      end

    rows =
      rows
      |> ordered(sort, state.order)
      |> Enum.map(fn row ->
        Map.merge(row, %{
          hidden?: tabbed? and tab_kind(row.kind) != active,
          selected?: row.uuid == selected,
          cheapest?: row.uuid in badges
        })
      end)

    %{
      tabs: tabs,
      active: active,
      sort: sort,
      sorts: if(fastest?(shown), do: Keyword.keys(@sorts), else: [:recommended, :cheapest]),
      sortable?: length(rows) >= 2,
      rows: rows,
      choice: Enum.find(rows, &(&1.selected? and &1.hidden?)),
      status: status(rows),
      refused: state.refused
    }
  end

  # Ready once an estimate changed a cell: a price, or "not available"; not
  # when every estimate failed or was limited (`:none`).
  defp status(rows) do
    cond do
      Enum.any?(rows, & &1.pending?) -> :pending
      Enum.any?(rows, &answered?(&1.estimate)) -> :ready
      true -> nil
    end
  end

  defp answered?({:ok, _presented}), do: true
  defp answered?(:unavailable), do: true
  defp answered?(_none), do: false

  # Group by group in tab order; within a group the order kept for the sort,
  # rows it does not know after it in the shop's order.
  defp ordered(rows, sort, order) do
    for {kind, kind_rows} <- group(rows),
        row <- order_group(kind_rows, sort, order, kind),
        do: row
  end

  defp order_group(rows, :recommended, _order, _kind), do: sort_rows(rows, :recommended)

  defp order_group(rows, _sort, order, kind) do
    case order && Map.get(order, kind) do
      kept when is_list(kept) ->
        positions = kept |> Enum.with_index() |> Map.new()
        Enum.sort_by(rows, &{Map.get(positions, &1.uuid, length(kept)), &1.index})

      nil ->
        sort_rows(rows, :recommended)
    end
  end
end
