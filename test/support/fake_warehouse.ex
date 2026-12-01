defmodule PhoenixKitEcommerce.Test.FakeWarehouse do
  @moduledoc """
  Stand-in for `PhoenixKitWarehouse` in the stock-tracking tests, so they run
  the same whether or not the optional `phoenix_kit_warehouse` dependency is
  resolved. Point `PhoenixKitEcommerce.StockTracking` at it with
  `put_state/1`; state lives in the application env and is cleared with
  `reset/0`.
  """

  alias PhoenixKitEcommerce.Test.FakeWarehouse.LineOptions
  alias PhoenixKitEcommerce.Test.FakeWarehouse.StockLedger

  @env_key :stock_tracking_modules
  @state_key :fake_warehouse_state

  @doc "Selects what the stub warehouse reports. Keys: `:enabled`, `:default_location`."
  def put_state(state) when is_list(state) do
    Application.put_env(:phoenix_kit_ecommerce, @state_key, state)
    use_fake()
  end

  # `WarehouseNotInstalled` is deliberately never defined: pointing
  # StockTracking at a module that does not exist is what "not installed" is.
  @doc "Simulates a host where the warehouse package is not installed."
  def put_not_installed do
    Application.put_env(:phoenix_kit_ecommerce, @env_key,
      warehouse: PhoenixKitEcommerce.Test.WarehouseNotInstalled,
      stock_ledger: PhoenixKitEcommerce.Test.WarehouseNotInstalled,
      line_options: PhoenixKitEcommerce.Test.WarehouseNotInstalled
    )
  end

  def reset do
    Application.delete_env(:phoenix_kit_ecommerce, @env_key)
    Application.delete_env(:phoenix_kit_ecommerce, @state_key)
  end

  defp use_fake do
    Application.put_env(:phoenix_kit_ecommerce, @env_key,
      warehouse: __MODULE__,
      stock_ledger: StockLedger,
      line_options: LineOptions
    )
  end

  def enabled?, do: state(:enabled, false)

  @doc false
  def state(key, default) do
    :phoenix_kit_ecommerce
    |> Application.get_env(@state_key, [])
    |> Keyword.get(key, default)
  end
end

defmodule PhoenixKitEcommerce.Test.FakeWarehouse.StockLedger do
  @moduledoc false

  alias PhoenixKitEcommerce.Test.FakeWarehouse

  def default_location_uuid, do: FakeWarehouse.state(:default_location, nil)
end

# What the shop asks of `PhoenixKitWarehouse.LineOptions`: the identity of a
# line, its item and the key/value pairs of its options, and how they read.
defmodule PhoenixKitEcommerce.Test.FakeWarehouse.LineOptions do
  @moduledoc false

  def line_key(%{} = line) do
    pairs = line |> options() |> Enum.map(&{&1["key"], &1["value"]})
    {line["item_uuid"], Enum.sort(pairs)}
  end

  def text(%{} = line) do
    case options(line) do
      [] -> nil
      options -> Enum.map_join(options, ", ", &option_text/1)
    end
  end

  defp options(line), do: line["options"] || []

  defp option_text(option) do
    name = option["name"] || humanize(option["key"])
    "#{name}: #{option["label"] || option["value"]}"
  end

  defp humanize(key) do
    {first, rest} = key |> String.replace(["_", "-"], " ") |> String.next_grapheme()
    String.upcase(first) <> rest
  end
end

# A Warehouse that has `line_key/1` and not `text/1`.
defmodule PhoenixKitEcommerce.Test.LineKeyOnly do
  @moduledoc false

  def line_key(line), do: {line["item_uuid"], []}
end

defmodule PhoenixKitEcommerce.Test.RaisingStockLedger do
  @moduledoc false

  alias PhoenixKitEcommerce.Test.FakeWarehouse

  def default_location_uuid, do: FakeWarehouse.state(:default_location, nil)
  def stock_for_items_at_location(_item_uuids, _location), do: raise("stock read failed")
end

defmodule PhoenixKitEcommerce.Test.RaisingWarehouse do
  @moduledoc false

  def enabled?, do: raise("warehouse probe failed")
end

defmodule PhoenixKitEcommerce.Test.RaisingSettings do
  @moduledoc false

  def get_setting_cached(_key, _default), do: raise("settings read failed")
end

defmodule PhoenixKitEcommerce.Test.ExitingSettings do
  @moduledoc false

  def get_setting_cached(_key, _default), do: exit(:sandbox_owner_exited)
end
