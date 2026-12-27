defmodule PhoenixKitEcommerce.Catalogue.ShopSectionsDigitalTest do
  @moduledoc """
  The shop delivers no files and enforces no download limits, so the item
  section offers no digital file, download limit or expiry input. Values
  already stored ride along as hidden inputs, so a save keeps them.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKitEcommerce.Catalogue.Extension

  defp render_section(ecommerce) do
    html =
      render_component(&Extension.item_section/1,
        form: nil,
        item: nil,
        data: %{"ecommerce" => ecommerce},
        current_language: "en"
      )

    LazyHTML.from_fragment(html)
  end

  defp inputs(document, name) do
    document |> LazyHTML.query(~s(input[name="#{name}"])) |> Enum.to_list()
  end

  test "no visible digital file, download limit or expiry input" do
    document = render_section(%{"product_type" => "digital"})

    for key <- ~w(file_uuid download_limit download_expiry_days) do
      assert inputs(document, "item[ecommerce][#{key}]") == []
    end

    refute LazyHTML.text(document) =~ "Download limit"
  end

  test "stored values are carried in hidden inputs" do
    uuid = Ecto.UUID.generate()

    document =
      render_section(%{
        "product_type" => "digital",
        "file_uuid" => uuid,
        "download_limit" => 3,
        "download_expiry_days" => 7
      })

    for {key, value} <- [
          {"file_uuid", uuid},
          {"download_limit", "3"},
          {"download_expiry_days", "7"}
        ] do
      [input] = inputs(document, "item[ecommerce][#{key}]")
      assert LazyHTML.attribute(input, "type") == ["hidden"]
      assert LazyHTML.attribute(input, "value") == [value]
    end
  end
end
