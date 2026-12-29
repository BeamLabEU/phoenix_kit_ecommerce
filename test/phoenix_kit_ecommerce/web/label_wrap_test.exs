defmodule PhoenixKitEcommerce.Web.LabelWrapTest do
  @moduledoc """
  The wrapping of the shop settings page, the category form and the two
  settings dialogs, in the rendered page. Deeper screens are listed in
  `PhoenixKitEcommerce.LabelWrapSourceTest`.
  """
  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.CartApiFixtures

  setup %{conn: conn} do
    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  # The labels holding an explanation that do not wrap.
  defp unwrapped(view) do
    labels =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("label.label")
      |> Enum.filter(&(&1 |> LazyHTML.query("p, span.fieldset-label") |> Enum.count() > 0))

    assert labels != []

    for label <- labels,
        not Enum.any?(LazyHTML.attribute(label, "class"), &(&1 =~ "whitespace-normal")),
        do: LazyHTML.to_html(label)
  end

  describe "the shop settings page" do
    setup %{conn: conn} do
      CartApiFixtures.product_with_options!(%{"a_very_long_option_key_of_a_csv" => ["a", "b"]})
      {:ok, view, _html} = live(conn, "/en/admin/shop/settings")
      {:ok, view: view}
    end

    test "the switches keep their text inside the card", %{view: view} do
      for event <- ["toggle_shop_translations_enabled", "toggle_shop_shopify_enabled"] do
        assert has_element?(view, "label.whitespace-normal input[phx-click='#{event}']")

        assert has_element?(
                 view,
                 "label.whitespace-normal:has(input[phx-click='#{event}']) .min-w-0"
               )
      end
    end

    test "the rows with buttons and radio choices go over to a second line", %{view: view} do
      assert has_element?(view, "div.flex-wrap > button[phx-click='reset_default_filters']")

      for name <- ~w(category_display_mode category_display catalog_vocabulary category_icon) do
        assert has_element?(view, "div.flex-wrap > label > input[name='#{name}']"), name
      end
    end

    test "the button of a long option key wraps inside the card", %{view: view} do
      button = "button.h-auto.max-w-full.flex-wrap[phx-click='add_metadata_filter']"
      assert has_element?(view, "#{button} span.break-all", "a_very_long_option_key_of_a_csv")
    end
  end

  test "the category form's explanations wrap", %{conn: conn} do
    {:ok, category} = Shop.create_category(%{"name" => %{"en" => "Wrapped"}})
    {:ok, view, _html} = live(conn, "/en/admin/shop/categories/#{category.uuid}/edit")

    for text <- [
          "Unlisted: products appear in search/catalog",
          "Featured Product (image fallback)",
          "Used as category image when no Storage image"
        ] do
      assert has_element?(view, "label.whitespace-normal", text), text
    end
  end

  test "the Add Option bar of the global options goes over to a second line", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings/options")

    assert has_element?(view, "div.flex-wrap > button[phx-click='show_add_modal']")
  end

  test "the import filter dialog", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings/import-configs")
    render_click(view, "show_add_modal")

    assert unwrapped(view) == []
  end

  test "the option dialog, with price modifiers", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings/options")
    render_click(view, "show_add_modal")

    render_change(view, "validate_form", %{
      "option" => %{
        "label" => "Size",
        "key" => "size",
        "type" => "select",
        "options" => %{"0" => "S", "1" => "M"}
      }
    })

    render_click(view, "toggle_affects_price")

    assert has_element?(view, "label.whitespace-normal input[name='option[allow_override]']")
    assert unwrapped(view) == []
  end
end
