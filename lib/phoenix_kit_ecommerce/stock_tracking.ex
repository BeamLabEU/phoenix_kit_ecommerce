defmodule PhoenixKitEcommerce.StockTracking do
  @moduledoc """
  The shop's "Stock tracking" switch, and the shop's only door to Warehouse's
  stock.

  The stored setting is `shop_stock_tracking_enabled` (module `shop`, default
  `"false"`). It only takes effect while the Warehouse module is installed and
  enabled: the effective state is `setting AND Warehouse installed AND
  Warehouse enabled`, so disabling or removing Warehouse later switches
  tracking off without anyone touching the setting.

  ## What is counted

  While tracking is in force (`location/0` answers a location) a sale is limited
  to the stock at Warehouse's default location, and a paid order writes that
  stock off (`PhoenixKitEcommerce.OrderStockHandler`). A catalogue item that
  ships is counted, and one with no stock row there has none: an item nobody
  has received is out of stock, as Warehouse itself reads it. A Legacy product
  has no warehouse item and an item that does not ship is not goods, so neither
  is limited (`item_uuid/1`).

  Stock is not reserved. A cart or an unpaid order holds nothing, so two
  shoppers can both be sold the last unit; the write-off of the second order
  finds the line short and flags it for the keeper.

  `phoenix_kit_warehouse` is an OPTIONAL dependency (see mix.exs). Its modules
  are reached through variable-module calls guarded by `Code.ensure_loaded?/1`,
  which is why no `@compile {:no_warn_undefined, ...}` is needed and why a host
  without the package compiles and runs this module unchanged.

  A full refund of a paid order either tells the keeper or puts the goods back
  (`refund_action/0`), and a sale that takes an item to or below its Warehouse
  minimum is named for a reminder (`crossed_minimum/1`).

  ## Lines by options

  `shop_warehouse_lines_by_options` (default `"false"`) decides what lines an
  order gives Warehouse (`WarehouseSourceKind.item_lines/1`): off, one line per
  item with the quantities summed; on, one line per item and chosen options,
  each carrying them, so the keeper sees which one to pick. Stock stays per
  item either way. It is independent of the tracking switch, because an
  internal order can be built from a shop order without it. A Warehouse that
  cannot keep options on a line (`line_options_supported?/0`) keeps getting the
  summed lines.

  The Warehouse modules and the settings reader can be replaced through the
  `:stock_tracking_modules` application env (keys `:warehouse`,
  `:stock_ledger`, `:goods_issues`, `:goods_issue`, `:goods_receipts`,
  `:min_stock`, `:line_options`, `:settings`); tests use it to simulate a
  missing package.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce.CartItem
  alias PhoenixKitEcommerce.Product
  alias PhoenixKitEcommerce.WarehouseSourceKind

  @setting_key "shop_stock_tracking_enabled"
  @low_threshold_key "shop_stock_low_threshold"
  @max_low_threshold 1000
  @refund_action_key "shop_stock_refund_action"
  @refund_actions ~w(notify receipt)
  @lines_by_options_key "shop_warehouse_lines_by_options"
  @unsupported_logged {__MODULE__, :lines_by_options_unsupported_logged}

  @type warehouse_status :: :not_installed | :disabled | :no_default_location | :ready

  @type shortage :: %{
          item_uuid: String.t(),
          requested: pos_integer(),
          available: non_neg_integer()
        }

  @doc "The stored setting alone. A read error counts as off."
  @spec setting_enabled?() :: boolean()
  def setting_enabled? do
    module(:settings, Settings).get_setting_cached(@setting_key, "false") == "true"
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  What the Warehouse module currently offers the shop.

  `:not_installed` when the package is not loaded, `:disabled` when it is
  installed but switched off (or its state cannot be read),
  `:no_default_location` when it is enabled but no default warehouse location
  is chosen yet, `:ready` otherwise.
  """
  @spec warehouse_status() :: warehouse_status()
  def warehouse_status do
    warehouse = module(:warehouse, PhoenixKitWarehouse)

    cond do
      not Code.ensure_loaded?(warehouse) -> :not_installed
      not warehouse_enabled?(warehouse) -> :disabled
      is_nil(default_location_uuid()) -> :no_default_location
      true -> :ready
    end
  end

  @doc "Effective state: the setting is on and Warehouse is installed and enabled."
  @spec enabled?() :: boolean()
  def enabled?, do: enabled?(warehouse_status())

  @doc "Effective state for a `warehouse_status/0` the caller already has."
  @spec enabled?(warehouse_status()) :: boolean()
  def enabled?(status) do
    setting_enabled?() and status in [:no_default_location, :ready]
  end

  @doc """
  The warehouse location stock is counted at, or `nil` while nothing is limited:
  tracking is off, or it is on and no default warehouse is chosen yet.
  """
  @spec location() :: String.t() | nil
  def location do
    if setting_enabled?() and warehouse_status() == :ready, do: default_location_uuid()
  end

  @doc """
  The warehouse item a product or a cart line is counted against, or `nil` when
  it is not counted (see the module doc). A line stored before lines carried
  `"requires_shipping"` counts as shipping.
  """
  @spec item_uuid(term()) :: String.t() | nil
  def item_uuid(%Product{requires_shipping: false}), do: nil
  def item_uuid(%Product{origin: :catalogue, uuid: uuid}), do: uuid
  def item_uuid(%CartItem{metadata: %{"requires_shipping" => false}}), do: nil

  def item_uuid(%CartItem{metadata: %{"catalogue_item_uuid" => uuid}}) when is_binary(uuid),
    do: uuid

  def item_uuid(_other), do: nil

  @doc """
  Whole units on hand of each item at `location/0`, every item in the answer
  (none on hand is `0`), or `:off` while nothing is limited.

  A read that fails is logged and counts as `:off`, like a broken availability
  hook: a Warehouse problem must not stop the shop from selling.
  """
  @spec on_hand([String.t()]) :: %{String.t() => non_neg_integer()} | :off
  def on_hand(item_uuids) when is_list(item_uuids) do
    case location() do
      nil -> :off
      location -> read_on_hand(item_uuids, location)
    end
  end

  # Cart quantities are whole units, so a fraction left in stock cannot be sold.
  defp read_on_hand(item_uuids, location) do
    ledger = module(:stock_ledger, PhoenixKitWarehouse.StockLedger)

    counted =
      item_uuids
      |> ledger.stock_for_items_at_location(location)
      |> Map.new(fn row ->
        {row.item_uuid, row.quantity |> Decimal.round(0, :floor) |> Decimal.to_integer()}
      end)

    Map.new(item_uuids, &{&1, Map.get(counted, &1, 0)})
  rescue
    error ->
      Logger.warning("[Shop] stock could not be read: #{Exception.message(error)}")
      :off
  end

  @doc "The items of `wanted` (`%{item_uuid => quantity}`) that stock does not cover."
  @spec shortages(%{String.t() => pos_integer()}) :: [shortage()]
  def shortages(wanted) when map_size(wanted) == 0, do: []

  def shortages(wanted) when is_map(wanted) do
    case on_hand(Map.keys(wanted)) do
      :off ->
        []

      stock ->
        for {item_uuid, requested} <- wanted, requested > stock[item_uuid] do
          %{item_uuid: item_uuid, requested: requested, available: stock[item_uuid]}
        end
    end
  end

  @doc "The stored `shop_warehouse_lines_by_options` setting. A read error counts as off."
  @spec lines_by_options?() :: boolean()
  def lines_by_options? do
    module(:settings, Settings).get_setting_cached(@lines_by_options_key, "false") == "true"
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc "Whether the installed Warehouse keeps product options on a document line."
  @spec line_options_supported?() :: boolean()
  def line_options_supported? do
    line_options = module(:line_options, PhoenixKitWarehouse.LineOptions)

    Code.ensure_loaded?(line_options) and function_exported?(line_options, :line_key, 1) and
      function_exported?(line_options, :text, 1)
  end

  @doc """
  Whether Warehouse is to get one line per item and options: the setting is on
  and Warehouse can take them. An older Warehouse is logged once per node.
  """
  @spec split_lines_by_options?() :: boolean()
  def split_lines_by_options? do
    lines_by_options?() and (line_options_supported?() or log_unsupported())
  end

  defp log_unsupported do
    unless :persistent_term.get(@unsupported_logged, false) do
      :persistent_term.put(@unsupported_logged, true)

      Logger.warning(
        "[Shop] #{@lines_by_options_key} is on, but the installed Warehouse cannot keep " <>
          "product options on its lines: the lines of an item are summed. Upgrade Warehouse."
      )
    end

    false
  end

  @doc """
  What Warehouse counts as one line of a document: the item and its options.
  Only to be asked while `line_options_supported?/0`.
  """
  @spec warehouse_line_key(map()) :: term()
  def warehouse_line_key(line),
    do: module(:line_options, PhoenixKitWarehouse.LineOptions).line_key(line)

  @doc """
  A document line's name, followed by its options when it has any; the options
  alone for a line without a name.
  """
  @spec line_name(map()) :: String.t() | nil
  def line_name(%{"options" => [_ | _]} = line) do
    with true <- line_options_supported?(),
         text when is_binary(text) <-
           module(:line_options, PhoenixKitWarehouse.LineOptions).text(line) do
      case String.trim(line["name"] || "") do
        "" -> text
        name -> "#{name} (#{text})"
      end
    else
      _ -> line["name"]
    end
  end

  def line_name(line), do: line["name"]

  @doc """
  Stores `lines_by_options?/0`. Turning it on is refused for a Warehouse that
  cannot take options; turning it off always works.
  """
  @spec set_lines_by_options(boolean()) ::
          {:ok, boolean()}
          | {:error, :warehouse_without_line_options | :stock_setting_update_failed}
  def set_lines_by_options(enabled) when is_boolean(enabled) do
    if enabled and not line_options_supported?() do
      {:error, :warehouse_without_line_options}
    else
      case Settings.update_boolean_setting_with_module(@lines_by_options_key, enabled, "shop") do
        {:ok, _} -> {:ok, enabled}
        _error -> {:error, :stock_setting_update_failed}
      end
    end
  end

  @doc """
  Posts the goods issue that takes a paid order's `lines` out of stock at
  `location`. Warehouse answers as `GoodsIssues.create_and_post/2` does: all the
  lines or none, and the order number as `external_ref` makes a second call
  `{:ok, :already_posted, issue}`. No person performs it, so it names no user.
  """
  @spec post_sale(map(), [map()], String.t()) ::
          {:ok, struct()} | {:ok, :already_posted, struct()} | {:error, term()}
  def post_sale(%{uuid: uuid, order_number: order_number}, lines, location) do
    module(:goods_issues, PhoenixKitWarehouse.GoodsIssues).create_and_post(
      %{
        location_uuid: location,
        lines: lines,
        reason: "sale",
        external_ref: order_number,
        source_refs: [%{"type" => WarehouseSourceKind.kind(), "uuid" => uuid}]
      },
      nil
    )
  end

  @doc """
  The posted sale that `post_sale/3` made for the order numbered
  `order_number`, or `nil` when there is none (it was never paid while tracking
  was in force, it was short and nothing was posted, or Warehouse is not
  installed). An issue the keeper posted by hand carries no such `external_ref`
  and is not found.
  """
  @spec sale_issue(String.t()) :: struct() | nil
  def sale_issue(order_number) when is_binary(order_number) do
    schema = module(:goods_issue, PhoenixKitWarehouse.GoodsIssue)

    if Code.ensure_loaded?(schema) do
      PhoenixKit.RepoHelper.repo().one(
        from(i in schema,
          where:
            i.external_ref == ^order_number and i.reason == "sale" and i.status == "posted" and
              is_nil(i.deleted_at),
          limit: 1
        )
      )
    end
  end

  @doc """
  Posts the goods receipt that puts back what the sale `issue` of a refunded
  order took out: the same lines (items, quantities and any options, whatever
  the lines-by-options setting says now), at the same location, with
  `"<order number>/return"` as `external_ref` (a second call is
  `{:ok, :already_posted, receipt}`) and the order as a source reference.
  """
  @spec post_return(map(), struct()) ::
          {:ok, struct()} | {:ok, :already_posted, struct()} | {:error, term()}
  def post_return(%{uuid: uuid, order_number: order_number}, issue) do
    lines =
      Enum.map(issue.lines, fn line ->
        line
        |> Map.take(["item_uuid", "name", "options"])
        |> Map.put("received_quantity", line["issued_quantity"])
      end)

    module(:goods_receipts, PhoenixKitWarehouse.GoodsReceipts).create_and_post(
      %{
        location_uuid: issue.location_uuid,
        lines: lines,
        external_ref: return_ref(order_number),
        note: "Return of refunded shop order #{order_number}",
        source_refs: [%{"type" => WarehouseSourceKind.kind(), "uuid" => uuid}]
      },
      nil
    )
  end

  @doc "The `external_ref` of the return receipt of the order numbered `order_number`."
  @spec return_ref(String.t()) :: String.t()
  def return_ref(order_number), do: order_number <> "/return"

  @doc """
  The items of a just-posted `issue` that it took to or below their minimum
  (Warehouse's per-item `MinStockSettings`, compared, as Warehouse's deficits
  are, with the stock of every warehouse together). An item is named only when
  the issue crossed the line, so a later sale of an item already below it
  names it again only after stock came back above.

  Best-effort: a failed read is logged and names nothing, because the write-off
  it follows has already been posted.
  """
  @spec crossed_minimum(struct()) :: [
          %{
            item_uuid: String.t(),
            name: String.t() | nil,
            on_hand: Decimal.t(),
            minimum: Decimal.t()
          }
        ]
  def crossed_minimum(issue) do
    minimums = module(:min_stock, PhoenixKitWarehouse.MinStockSettings)
    ledger = module(:stock_ledger, PhoenixKitWarehouse.StockLedger)

    # Per item, whatever the number of its lines (one per chosen options).
    items = Enum.uniq_by(issue.lines, & &1["item_uuid"])

    issued =
      Enum.reduce(issue.lines, %{}, fn line, acc ->
        quantity = decimal(line["issued_quantity"])
        Map.update(acc, line["item_uuid"], quantity, &Decimal.add(&1, quantity))
      end)

    totals =
      items
      |> Enum.map(& &1["item_uuid"])
      |> ledger.stock_for_items()
      |> Enum.reduce(%{}, fn row, acc ->
        Map.update(acc, row.item_uuid, decimal(row.quantity), &Decimal.add(&1, row.quantity))
      end)

    Enum.flat_map(items, fn line ->
      item_uuid = line["item_uuid"]
      minimum = decimal(minimums.get_min_quantity(item_uuid))
      on_hand = Map.get(totals, item_uuid, Decimal.new(0))
      before = Decimal.add(on_hand, issued[item_uuid])

      if Decimal.gt?(minimum, 0) and not Decimal.gt?(on_hand, minimum) and
           Decimal.gt?(before, minimum),
         do: [%{item_uuid: item_uuid, name: line["name"], on_hand: on_hand, minimum: minimum}],
         else: []
    end)
  rescue
    error ->
      Logger.warning("[Shop] low stock could not be checked: #{Exception.message(error)}")
      []
  end

  defp decimal(%Decimal{} = value), do: value
  defp decimal(value) when is_integer(value), do: Decimal.new(value)
  defp decimal(value) when is_binary(value), do: Decimal.new(value)
  defp decimal(_other), do: Decimal.new(0)

  @doc """
  At or below how many units on hand the product page says how many are left
  (`shop_stock_low_threshold`). `0`, the default, never says it. A stored value
  that is not a whole number from `0` to `#{@max_low_threshold}`, or a read that
  fails, is `0`.
  """
  @spec low_stock_threshold() :: non_neg_integer()
  def low_stock_threshold do
    case module(:settings, Settings).get_setting_cached(@low_threshold_key, "0") do
      value when is_binary(value) -> parse_threshold(value)
      _other -> 0
    end
  rescue
    _ -> 0
  catch
    :exit, _ -> 0
  end

  defp parse_threshold(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n in 0..@max_low_threshold -> n
      _other -> 0
    end
  end

  @doc "The largest `low_stock_threshold/0` that can be stored."
  @spec max_low_stock_threshold() :: pos_integer()
  def max_low_stock_threshold, do: @max_low_threshold

  @doc "Stores `low_stock_threshold/0`. Takes a whole number or its string."
  @spec set_low_stock_threshold(integer() | String.t()) ::
          {:ok, non_neg_integer()}
          | {:error, :invalid_low_stock_threshold | :stock_setting_update_failed}
  def set_low_stock_threshold(value) when is_integer(value),
    do: set_low_stock_threshold(Integer.to_string(value))

  def set_low_stock_threshold(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n in 0..@max_low_threshold ->
        case Settings.update_setting_with_module(@low_threshold_key, Integer.to_string(n), "shop") do
          {:ok, _} -> {:ok, n}
          _error -> {:error, :stock_setting_update_failed}
        end

      _other ->
        {:error, :invalid_low_stock_threshold}
    end
  end

  def set_low_stock_threshold(_value), do: {:error, :invalid_low_stock_threshold}

  @doc """
  What a full refund of a paid order does to the goods its sale took out
  (`shop_stock_refund_action`): `"notify"`, the default, tells the shop's
  operators and the warehouse keepers, who know whether the goods came back;
  `"receipt"` puts them back in stock with a goods receipt. A refund does not
  say whether the goods came back, so anything else stored, or a read that
  fails, is `"notify"`.
  """
  @spec refund_action() :: String.t()
  def refund_action do
    case module(:settings, Settings).get_setting_cached(@refund_action_key, "notify") do
      "receipt" -> "receipt"
      _other -> "notify"
    end
  rescue
    _ -> "notify"
  catch
    :exit, _ -> "notify"
  end

  @doc "The values `refund_action/0` answers."
  @spec refund_actions() :: [String.t()]
  def refund_actions, do: @refund_actions

  @doc "Stores `refund_action/0`."
  @spec set_refund_action(String.t()) ::
          {:ok, String.t()} | {:error, :invalid_refund_action | :stock_setting_update_failed}
  def set_refund_action(action) when action in @refund_actions do
    case Settings.update_setting_with_module(@refund_action_key, action, "shop") do
      {:ok, _} -> {:ok, action}
      _error -> {:error, :stock_setting_update_failed}
    end
  end

  def set_refund_action(_action), do: {:error, :invalid_refund_action}

  @doc """
  Stores the setting. Turning it on while Warehouse is missing or off is
  refused here, not only greyed out in the UI; turning it off always works.
  """
  @spec set_enabled(boolean()) ::
          {:ok, boolean()}
          | {:error, :warehouse_not_installed | :warehouse_disabled | :update_failed}
  def set_enabled(false), do: store(false)

  def set_enabled(true) do
    case warehouse_status() do
      :not_installed -> {:error, :warehouse_not_installed}
      :disabled -> {:error, :warehouse_disabled}
      _enabled -> store(true)
    end
  end

  defp store(value) do
    case Settings.update_boolean_setting_with_module(@setting_key, value, "shop") do
      {:ok, _} -> {:ok, value}
      _error -> {:error, :update_failed}
    end
  end

  defp warehouse_enabled?(warehouse) do
    warehouse.enabled?() == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp default_location_uuid do
    module(:stock_ledger, PhoenixKitWarehouse.StockLedger).default_location_uuid()
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp module(key, default) do
    :phoenix_kit_ecommerce
    |> Application.get_env(:stock_tracking_modules, [])
    |> Keyword.get(key, default)
  end
end
