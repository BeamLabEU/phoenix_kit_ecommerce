defmodule PhoenixKitEcommerce.Web.ShippingComparison do
  @moduledoc """
  The list of shipping methods as a comparison, shared by the checkout's
  shipping step and the cart page (rendered by
  `PhoenixKitEcommerce.Web.Components.ShippingMethodList`).

  A row is a method, shown with its service in effect (the shopper's choice
  for the selected method, the default of any other) and grouped by what that
  service delivers to: pickup points, an address ("Courier"), or nothing the
  shopper gives ("Other": a fixed price, free shipping, collection; also a
  carrier method whose service could not be looked up). The kinds come from
  `Web.ShippingCity`, which looks every listed method's service up anyway.

    * **Tabs.** One per group that has rows, only when there are two or more
      groups. A tab shows its count and its lowest known price. The active
      tab is the one the shopper chose, else the one holding the selected
      method, else the first. A tab is a filter of the one radio group: the
      rows of the other tabs stay in the page, hidden, so switching a tab
      changes nothing in the cart, keeps the selection (and the open
      destination picker) and asks no carrier.
    * **Sort.** `:recommended` (the shop's order, the default), `:cheapest`
      (known prices up, a free method as 0; rows with no price - waiting,
      "Calculated for your address", not available, paid on delivery -
      after them; ties keep the shop's order), `:fastest` (offered only when
      at least two rows know their delivery time: the carrier's ETA, else the
      method's estimated days; rows without one last). Per group, kept for
      the page's life, never stored on the cart.
    * **When rows move.** The order of a sort other than `:recommended` is
      worked out when the sort is chosen and on every update while no row
      of the list waits for an estimate; while one waits, the order shown is
      kept (rows new to the list go after it). So the rows move once, when a
      wave of estimates has settled, never per answer.
    * **"Cheapest".** In the tab shown (the whole list without tabs), on the
      row with the lowest price once no row of the tab waits, when at least
      two rows have a price and the lowest is below another. Every row tied
      for it gets the badge; when the lowest is a free method its FREE says
      it, and no row gets one.

  The state is the `:shipping_comparison` assign: `%{methods, tab, sort,
  order, view}`. Tab and sort events change nothing else and ask nothing.
  """

  import Phoenix.Component, only: [assign: 3]

  @tabs [pickup_point: "pickup", address: "courier", none: "other"]
  @sorts [recommended: "recommended", cheapest: "cheapest", fastest: "fastest"]
  @unpriced_statuses [:needs_destination, :missing, :stale]

  @type kind :: :pickup_point | :address | :none
  @type sort :: :recommended | :cheapest | :fastest
  @type price :: {:amount, Decimal.t()} | :free | :loading | :none

  # -- the page ----------------------------------------------------------

  @doc """
  Brings the comparison up to date for the `methods` the page lists (`[]`
  when it lists none), reading the page's `:cart`, `:shipping_presented`,
  `:shipping_estimate_rows` and `:shipping_city`. Call it after those.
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
        kinds(assigns),
        Date.utc_today()
      )

    order = next_order(rows, effective_sort(state.sort, rows), state.order)
    state = %{state | order: order}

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

  @doc "The value of `phx-value-tab` of a tab."
  @spec tab_slug(kind()) :: String.t()
  def tab_slug(kind), do: Keyword.fetch!(@tabs, kind)

  @doc "The value of `phx-value-sort` of a sort."
  @spec sort_name(sort()) :: String.t()
  def sort_name(sort), do: Keyword.fetch!(@sorts, sort)

  defp state(socket) do
    Map.get(socket.assigns, :shipping_comparison) ||
      %{methods: [], tab: nil, sort: :recommended, order: nil, view: nil}
  end

  defp put_state(socket, changes) do
    assign(socket, :shipping_comparison, Map.merge(state(socket), Map.new(changes)))
  end

  defp kinds(%{shipping_city: %{kinds: kinds}}) when is_map(kinds), do: kinds
  defp kinds(_assigns), do: %{}

  # -- rows --------------------------------------------------------------

  @doc """
  The rows of `methods` (in the shop's order): `%{uuid, method, index, kind,
  presented, estimate, price, eta, days}`.
  """
  @spec rows([map()], map(), map(), map(), Date.t()) :: [map()]
  def rows(methods, presented, estimates, kinds, today) do
    methods
    |> Enum.with_index()
    |> Enum.map(fn {method, index} ->
      shown = Map.get(presented, method.uuid)
      estimate = Map.get(estimates, method.uuid)
      eta = shown && eta(shown, estimate, method)

      %{
        uuid: method.uuid,
        method: method,
        index: index,
        kind: tab_kind(Map.get(kinds, method.uuid)),
        presented: shown,
        estimate: estimate,
        price: if(shown, do: row_price(shown, estimate), else: :none),
        eta: eta,
        days: eta_days(eta, today)
      }
    end)
  end

  @doc """
  What the price cell of a row shows (the cases of
  `ShippingDisplay.method_price/1`): an amount, `:free`, `:loading` (asked),
  or `:none` (paid on delivery, not available, "Calculated for your address").
  """
  @spec row_price(map(), term()) :: price()
  def row_price(%{pay_on_delivery?: true}, _estimate), do: :none
  def row_price(%{free?: true}, _estimate), do: :free

  def row_price(%{quote_status: status}, estimate) when status in @unpriced_statuses do
    case estimate do
      {:ok, %{price: %Decimal{} = price}} -> {:amount, price}
      :loading -> :loading
      _none -> :none
    end
  end

  def row_price(%{quote_status: :unavailable}, _estimate), do: :none
  def row_price(%{price: %Decimal{} = price}, _estimate), do: {:amount, price}
  def row_price(_presented, _estimate), do: :none

  @doc """
  The delivery time of a row: the ETA of the cart's own quote, else of the
  estimate, else the method's estimated days; `nil` without any.
  """
  @spec eta(map(), term(), map()) :: map() | nil
  def eta(presented, estimate, method) do
    quote_eta(presented) || estimate_eta(estimate) || method_eta(method)
  end

  defp quote_eta(%{estimate: %{eta: eta}}) when is_map(eta), do: eta
  defp quote_eta(_presented), do: nil

  defp estimate_eta({:ok, presented}), do: quote_eta(presented)
  defp estimate_eta(_estimate), do: nil

  defp method_eta(%{estimated_days_min: min, estimated_days_max: max})
       when is_integer(min) or is_integer(max),
       do: %{min_days: min, max_days: max, date: nil}

  defp method_eta(_method), do: nil

  @doc "`{slowest, earliest}` days of a delivery time, from `today` for a date; `nil` without one."
  @spec eta_days(term(), Date.t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def eta_days(eta, today) when is_map(eta) do
    date = eta |> get(:date) |> date()
    min = eta |> get(:min_days) |> integer()
    max = eta |> get(:max_days) |> integer()

    cond do
      date -> {max(Date.diff(date, today), 0), max(Date.diff(date, today), 0)}
      min || max -> {max || min, min || max}
      true -> nil
    end
  end

  def eta_days(_eta, _today), do: nil

  defp get(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp date(%Date{} = date), do: date

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _error -> nil
    end
  end

  defp date(_value), do: nil

  defp integer(value) when is_integer(value), do: value

  defp integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _error -> nil
    end
  end

  defp integer(_value), do: nil

  defp tab_kind(kind) when kind in [:pickup_point, :address], do: kind
  defp tab_kind(_none_or_unknown), do: :none

  # -- groups, tabs ------------------------------------------------------

  @doc "The rows by kind, in tab order (pickup points, courier, other); no empty group."
  @spec group([map()]) :: [{kind(), [map()]}]
  def group(rows) do
    by_kind = Enum.group_by(rows, &tab_kind(&1.kind))

    for {kind, _slug} <- @tabs, kind_rows = Map.get(by_kind, kind), do: {kind, kind_rows}
  end

  @doc "The count of rows and their lowest known price (`:free`, a `Decimal` or `nil`)."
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

  @doc "The tab shown: the shopper's choice, else the selected method's, else the first."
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

  @doc "The rows in the order of `sort` (see the moduledoc)."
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

  @doc "Whether at least two rows know their delivery time (`:fastest` is offered)."
  @spec fastest?([map()]) :: boolean()
  def fastest?(rows), do: Enum.count(rows, & &1.days) >= 2

  defp effective_sort(:fastest, rows), do: if(fastest?(rows), do: :fastest, else: :recommended)
  defp effective_sort(sort, _rows), do: sort

  @doc """
  The order to keep (uuids, per group in tab order) for `sort`: `nil` for
  `:recommended`; worked out from the rows when none waits or there is no
  `previous` order; else `previous`.
  """
  @spec next_order([map()], sort(), [String.t()] | nil) :: [String.t()] | nil
  def next_order(_rows, :recommended, _previous), do: nil

  def next_order(rows, sort, previous) do
    if is_nil(previous) or not Enum.any?(rows, &(&1.price == :loading)) do
      for {_kind, kind_rows} <- group(rows), row <- sort_rows(kind_rows, sort), do: row.uuid
    else
      previous
    end
  end

  # -- the badge ---------------------------------------------------------

  @doc "The uuids of the rows that get the \"Cheapest\" badge among `rows` (see the moduledoc)."
  @spec cheapest([map()]) :: [String.t()]
  def cheapest(rows) do
    priced = Enum.filter(rows, &priced?/1)

    with false <- Enum.any?(rows, &(&1.price == :loading)),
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

  @doc """
  What the list renders: `%{tabs, active, sort, sorts, sortable?, rows}`.
  `tabs` is `[]` with fewer than two groups (then `active` is `nil` and every
  row is shown); each row gets `hidden?`, `selected?` and `cheapest?`.
  """
  @spec view([map()], map(), String.t() | nil) :: map()
  def view(rows, state, selected) do
    groups = group(rows)
    tabbed? = length(groups) >= 2
    active = if tabbed?, do: active_tab(groups, state.tab, selected)
    sort = effective_sort(state.sort, rows)
    shown = if tabbed?, do: Enum.filter(rows, &(tab_kind(&1.kind) == active)), else: rows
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

    %{
      tabs: tabs,
      active: active,
      sort: sort,
      sorts:
        if(fastest?(rows),
          do: [:recommended, :cheapest, :fastest],
          else: [:recommended, :cheapest]
        ),
      sortable?: length(rows) >= 2,
      rows:
        rows
        |> ordered(sort, state.order)
        |> Enum.map(fn row ->
          Map.merge(row, %{
            hidden?: tabbed? and tab_kind(row.kind) != active,
            selected?: row.uuid == selected,
            cheapest?: row.uuid in badges
          })
        end)
    }
  end

  # Recommended: the shop's order, grouped. Otherwise the order kept, rows it
  # does not know after it in the shop's order.
  defp ordered(rows, :recommended, _order),
    do: for({_kind, kind_rows} <- group(rows), row <- kind_rows, do: row)

  defp ordered(rows, _sort, nil), do: ordered(rows, :recommended, nil)

  defp ordered(rows, _sort, order) do
    positions = order |> Enum.with_index() |> Map.new()
    Enum.sort_by(rows, &{Map.get(positions, &1.uuid, length(order)), &1.index})
  end
end
