defmodule PhoenixKitEcommerce.Web.ImportsSlotKeysTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Import.OptionBuilder
  alias PhoenixKitEcommerce.Import.ProductTransformer
  alias PhoenixKitEcommerce.Web.Imports

  defp csv_option(name, position),
    do: %{name: name, position: position, values: ["#{name} 1", "#{name} 2"]}

  defp slot_keys(names) do
    names
    |> Enum.with_index(1)
    |> Enum.map(fn {name, position} -> csv_option(name, position) end)
    |> Imports.build_initial_mappings([])
    |> Enum.map(& &1.slot_key)
  end

  test "Latin names keep the slot keys they always had" do
    assert slot_keys(["Cup Color", "Size"]) == ["cup_color", "size"]
  end

  # Regression: the wizard stripped every character outside [a-z0-9_], so both
  # Cyrillic options were proposed the slot "" and shared one set of values.
  test "non-Latin names get distinct slot keys, the ones the importer uses" do
    names = ["Цвет", "Размер"]
    keys = slot_keys(names)

    assert keys == ProductTransformer.option_keys(names)
    assert [color, size] = keys
    assert color != "" and size != "" and color != size
  end

  test "each mapped non-Latin option keeps its own slot and values" do
    mappings =
      for {name, slot} <- Enum.zip(["Цвет", "Размер"], slot_keys(["Цвет", "Размер"])),
          do: %{"csv_name" => name, "slot_key" => slot, "source_key" => "x", "label" => name}

    row = %{
      "Option1 Name" => "Цвет",
      "Option1 Value" => "Красный",
      "Option2 Name" => "Размер",
      "Option2 Value" => "XL",
      "Variant Price" => "10.00"
    }

    assert %{option_slots: [%{slot: a, values: ["Красный"]}, %{slot: b, values: ["XL"]}]} =
             OptionBuilder.build_extended([row], option_mappings: mappings)

    assert a != b
  end
end
