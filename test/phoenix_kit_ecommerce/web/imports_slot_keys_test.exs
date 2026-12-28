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

  # Regression: the mapping step derives slot keys over the file's option
  # names sorted by name (`CSVAnalyzer`), the importer over the product's
  # options in column order. Names that romanize to nothing — CJK here —
  # fall back to positional keys on both sides, so the same option got
  # different keys from the two derivations whenever the orders differed.
  # `_option_values` healed itself by merging the slot-keyed values over,
  # but `_price_modifiers` stayed on the importer-side keys: orphaned, or
  # read by the other option. The importer now keys both maps by the
  # mapping's slot key.
  test "price modifiers follow the mapping's slot key when the two key derivations disagree" do
    # Column order is 颜色 then 尺寸; sorted by name (the mapping step's
    # order) 尺寸 (U+5C3A) comes before 颜色 (U+989C).
    column_order = ["颜色", "尺寸"]
    sorted_order = ["尺寸", "颜色"]

    mappings =
      for {name, slot} <- Enum.zip(sorted_order, slot_keys(sorted_order)),
          do: %{"csv_name" => name, "slot_key" => slot, "source_key" => "x", "label" => name}

    slot_key_of = Map.new(mappings, fn m -> {m["csv_name"], m["slot_key"]} end)

    # The precondition: neither name romanizes, so both sides fall back to
    # positional keys — and disagree, cross-wise.
    assert ProductTransformer.option_keys(column_order) == ["option1", "option2"]
    assert slot_key_of["颜色"] == "option2"
    assert slot_key_of["尺寸"] == "option1"

    rows = [
      %{
        "Title" => "Vase",
        "Variant Price" => "10.00",
        "Option1 Name" => "颜色",
        "Option1 Value" => "红色",
        "Option2 Name" => "尺寸",
        "Option2 Value" => "大"
      },
      %{
        "Title" => "Vase",
        "Variant Price" => "15.00",
        "Option1 Name" => "颜色",
        "Option1 Value" => "蓝色",
        "Option2 Name" => "尺寸",
        "Option2 Value" => "小"
      }
    ]

    attrs =
      ProductTransformer.transform_extended("vase", rows, %{"other" => "category-uuid"}, nil,
        option_mappings: mappings
      )

    modifiers = attrs.metadata["_price_modifiers"]

    # Keyed by the slot keys the product's options are built with, each
    # holding its own option's modifiers — not the importer-side positional
    # keys, which here belong to the other option.
    assert Map.keys(modifiers) |> Enum.sort() == ["option1", "option2"]
    assert Map.keys(modifiers[slot_key_of["颜色"]]) |> Enum.sort() == ["红色", "蓝色"]
    assert Map.keys(modifiers[slot_key_of["尺寸"]]) |> Enum.sort() == ["大", "小"]
  end
end
