defmodule PhoenixKitEcommerce.Import.ProductTransformerOptionKeysTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Import.ProductTransformer

  test "Latin names keep the keys they always had" do
    assert ProductTransformer.option_keys(["Size", "Main Color"]) == ["size", "main_color"]
  end

  # Regression: every character outside [a-z0-9_] was deleted, so both
  # Cyrillic names became "" and the second option overwrote the first.
  test "non-Latin names are romanized and stay distinct" do
    [color, size] = ProductTransformer.option_keys(["Цвет", "Размер"])
    assert color != ""
    assert size != ""
    assert color != size
  end

  test "an empty or repeated key falls back to the option's position" do
    assert ProductTransformer.option_keys(["Size", "size", "!!!", nil]) ==
             ["size", "option2", "option3", "option4"]
  end

  test "the positional key never repeats an option named like one" do
    assert ProductTransformer.option_keys(["Option2", "!!!"]) == ["option2", "option3"]
  end
end
