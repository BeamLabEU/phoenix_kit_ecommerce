defmodule PhoenixKitEcommerce.Web.LanguageNamesPagesTest do
  @moduledoc """
  The three admin menus that show an enabled language by name.

  Core names them (`Languages.display_name/2`): two variants of English are
  enabled, so both keep their regions, and French, a lone variant, loses its.
  """
  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  setup %{conn: conn} do
    {:ok, _} = Settings.update_boolean_setting_with_module("languages_enabled", true, "languages")

    {:ok, _} =
      Settings.update_json_setting_with_module(
        "languages_config",
        %{
          "languages" => [
            language("en-US", "English (United States)", true),
            language("en-GB", "English (United Kingdom)", false),
            language("fr-FR", "French (France)", false)
          ]
        },
        "languages"
      )

    on_exit(fn -> Settings.update_setting("languages_enabled", "false") end)

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en-US" => "Vase"},
        "slug" => %{"en-US" => "language-names-#{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active"
      })

    %{conn: put_test_scope(conn, fake_scope()), product: product}
  end

  defp language(code, name, default?) do
    %{"code" => code, "name" => name, "is_default" => default?, "is_enabled" => true}
  end

  test "the product preview switcher names each language in its button's title", %{
    conn: conn,
    product: product
  } do
    {:ok, view, _html} = live(conn, "/en/admin/shop/products/#{product.uuid}")

    for {code, name} <- [
          {"en-US", "English (United States)"},
          {"en-GB", "English (United Kingdom)"},
          {"fr-FR", "French"}
        ] do
      assert has_element?(
               view,
               ~s(button[phx-click="switch_preview_language"][phx-value-language="#{code}"][title="#{name}"])
             )
    end
  end

  test "the order-email language menu", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings")

    for {code, name} <- [
          {"en-US", "English (United States)"},
          {"en-GB", "English (United Kingdom)"},
          {"fr-FR", "French"}
        ] do
      assert has_element?(
               view,
               ~s(#shop-order-email-language option[value="#{code}"]),
               name
             )
    end
  end

  test "the translation tabs of the product form", %{conn: conn, product: product} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/products/#{product.uuid}/edit")

    # The region of a lone variant is dropped.
    assert has_element?(
             view,
             ~s(button[phx-click="switch_language"][phx-value-language="fr-FR"]),
             "French"
           )

    british =
      view
      |> element(~s(button[phx-click="switch_language"][phx-value-language="en-GB"]))
      |> render()

    # Beside en-US the region stays, or the two tabs would read the same.
    assert british =~ "English (United Kingdom)"
  end
end
