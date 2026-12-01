defmodule PhoenixKitEcommerce.WarehouseLinesByOptionsTest do
  @moduledoc """
  `shop_warehouse_lines_by_options`: off (the default) the shop gives
  Warehouse one summed line per item; on, one line per item and chosen
  options, each carrying them. A Warehouse that cannot take options keeps
  getting the summed lines.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce.StockTracking
  alias PhoenixKitEcommerce.Test.FakeWarehouse
  alias PhoenixKitEcommerce.WarehouseSourceKind, as: Kind

  @item "0192a7c0-0000-7000-8000-00000000000a"
  @key "shop_warehouse_lines_by_options"

  setup do
    FakeWarehouse.put_state(enabled: true, default_location: "loc-1")
    :persistent_term.erase({StockTracking, :lines_by_options_unsupported_logged})

    # The settings cache is ETS-backed and is not rolled back by the sandbox.
    on_exit(fn ->
      Settings.update_boolean_setting_with_module(@key, false, "shop")
      FakeWarehouse.reset()
    end)

    :ok
  end

  defp turn_on, do: {:ok, true} = StockTracking.set_lines_by_options(true)

  defp line(quantity, size, label, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "product",
        "name" => "Shirt",
        "sku" => "SH",
        "quantity" => quantity,
        "catalogue_item_uuid" => @item,
        "selected_specs" => %{"size" => label},
        "selected_spec_keys" => %{"size" => size}
      },
      extra
    )
  end

  defp option(value, label), do: %{"key" => "size", "value" => value, "label" => label}

  defp summary(lines),
    do: Enum.map(lines, &{&1["required_quantity"], Map.get(&1, "options")})

  test "off by default: the lines of an item are summed and carry no options" do
    refute StockTracking.lines_by_options?()

    assert [line] = Kind.item_lines([line(2, "m", "M"), line(1, "l", "L")])
    assert line["required_quantity"] == "3"
    refute Map.has_key?(line, "options")
  end

  test "on: one line per item and options, in the order of the order" do
    turn_on()

    lines = Kind.item_lines([line(2, "m", "M"), line(1, "l", "L"), line(3, "m", "M")])

    assert summary(lines) == [{"5", [option("m", "M")]}, {"1", [option("l", "L")]}]
    assert Enum.all?(lines, &(&1["item_uuid"] == @item and &1["name"] == "Shirt"))
  end

  test "on: several options are ordered by key, whatever order the line stored them in" do
    turn_on()

    two = fn quantity ->
      line(quantity, "m", "M", %{
        "selected_specs" => %{"size" => "M", "color" => "Punane"},
        "selected_spec_keys" => %{"size" => "m", "color" => "red"}
      })
    end

    assert [{"3", [color, size]}] = summary(Kind.item_lines([two.(1), two.(2)]))
    assert color == %{"key" => "color", "value" => "red", "label" => "Punane"}
    assert size == option("m", "M")
  end

  test "on: a line without value keys is told apart by its labels" do
    turn_on()

    unkeyed = fn quantity, label ->
      quantity |> line(nil, label) |> Map.delete("selected_spec_keys")
    end

    assert summary(Kind.item_lines([unkeyed.(1, "M"), unkeyed.(2, "L")])) ==
             [{"1", [option("M", "M")]}, {"2", [option("L", "L")]}]
  end

  test "on: a list value reads as one value, and a blank one as no option" do
    turn_on()

    listed =
      line(1, "a", "A", %{
        "selected_specs" => %{"extras" => ["A", "B"], "note" => ""},
        "selected_spec_keys" => %{"extras" => ["a", "b"]}
      })

    assert [{"1", [%{"key" => "extras", "value" => "a, b", "label" => "A, B"}]}] =
             summary(Kind.item_lines([listed]))
  end

  test "on: a list value is the same line whatever order it was stored in" do
    turn_on()

    listed = fn values, labels ->
      line(1, "a", "A", %{
        "selected_specs" => %{"extras" => labels},
        "selected_spec_keys" => %{"extras" => values}
      })
    end

    assert [{"2", [%{"value" => "a, b", "label" => "A, B"}]}] =
             summary(
               Kind.item_lines([listed.(["b", "a"], ["B", "A"]), listed.(~w(a b), ~w(A B))])
             )
  end

  test "on: option keys that differ only in spaces or control characters are one option" do
    turn_on()

    doubled =
      line(1, "m", "M", %{
        "selected_specs" => %{"size" => "M", " size " => "M", "si\u0000ze" => "M"},
        "selected_spec_keys" => %{"size" => "m", " size " => "m", "si\u0000ze" => "m"}
      })

    assert [{"3", [%{"key" => "size", "value" => "m", "label" => "M"}]}] =
             summary(Kind.item_lines([doubled, line(2, "m", "M")]))
  end

  test "on: options are kept within what Warehouse takes" do
    turn_on()
    long = String.duplicate("ä", 300)
    keys = for n <- 10..34, do: "k#{n}"

    many =
      line(1, "m", "M", %{
        "selected_specs" => Map.new(keys, &{&1, long}),
        "selected_spec_keys" => Map.new(keys, &{&1, "v"})
      })

    assert [%{"options" => options}] = Kind.item_lines([many])
    assert Enum.map(options, & &1["key"]) == Enum.take(keys, 20)
    assert Enum.all?(options, &(&1["label"] == String.duplicate("ä", 255)))
  end

  test "on: lines with and without options stay apart, and one without has no key" do
    turn_on()

    plain = line(4, "m", "M", %{"selected_specs" => %{}, "selected_spec_keys" => %{}})

    assert [{"4", nil}, {"1", [_]}] = summary(Kind.item_lines([plain, line(1, "m", "M")]))
  end

  test "a Warehouse that cannot take options keeps getting summed lines, logged once" do
    turn_on()

    Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
      line_options: PhoenixKitEcommerce.Test.WarehouseNotInstalled
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for _ <- 1..2 do
          assert summary(Kind.item_lines([line(2, "m", "M"), line(1, "l", "L")])) ==
                   [{"3", nil}]
        end
      end)

    assert length(String.split(log, "cannot keep product options")) == 2
    refute StockTracking.split_lines_by_options?()
  end

  test "a Warehouse with only half of what the shop calls cannot take options" do
    Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
      line_options: PhoenixKitEcommerce.Test.LineKeyOnly
    )

    refute StockTracking.line_options_supported?()

    assert {:error, :warehouse_without_line_options} = StockTracking.set_lines_by_options(true)
  end

  test "a line's name is followed by its options, and stands for them when it has none" do
    options = [option("m", "M")]

    assert StockTracking.line_name(%{"name" => "Shirt", "options" => options}) ==
             "Shirt (Size: M)"

    for name <- [nil, "", "  "] do
      assert StockTracking.line_name(%{"name" => name, "options" => options}) == "Size: M"
    end

    assert StockTracking.line_name(%{"name" => "Shirt"}) == "Shirt"
  end

  describe "the stand-in for Warehouse's line options" do
    @describetag :warehouse_line_options

    @compile {:no_warn_undefined, [PhoenixKitWarehouse.LineOptions]}

    test "answers as the real module does" do
      m = option("m", "M")
      red = %{"key" => "color", "value" => "red"}

      lines = [
        %{"item_uuid" => @item, "name" => "Shirt"},
        %{"item_uuid" => @item, "options" => nil},
        %{"item_uuid" => @item, "options" => []},
        %{"item_uuid" => @item, "options" => [m, red]},
        %{"item_uuid" => @item, "options" => [red, Map.put(m, "label", "Medium")]},
        %{"item_uuid" => @item, "options" => [%{"key" => "main_color", "value" => "red"}]},
        %{"item_uuid" => @item, "options" => [Map.put(m, "name", "Suurus")]}
      ]

      for line <- lines do
        assert FakeWarehouse.LineOptions.line_key(line) ==
                 PhoenixKitWarehouse.LineOptions.line_key(line),
               inspect(line)

        assert FakeWarehouse.LineOptions.text(line) ==
                 PhoenixKitWarehouse.LineOptions.text(line),
               inspect(line)
      end
    end
  end

  test "the setting is stored under the shop module and turned off again" do
    turn_on()
    assert StockTracking.lines_by_options?()
    assert Settings.get_boolean_setting(@key, false)

    {:ok, false} = StockTracking.set_lines_by_options(false)
    refute StockTracking.lines_by_options?()
  end

  test "a settings read that fails counts as off" do
    turn_on()

    Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
      settings: PhoenixKitEcommerce.Test.RaisingSettings
    )

    refute StockTracking.lines_by_options?()
  end
end
