defmodule PhoenixKitEcommerce.Web.LabelWrapTest do
  @moduledoc """
  The explanations of the two settings dialogs, in the rendered page. The
  whole list is in `PhoenixKitEcommerce.LabelWrapSourceTest`.
  """
  use PhoenixKitEcommerce.LiveCase, async: false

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

  test "the import filter dialog", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings/import-configs")
    render_click(view, "show_add_modal")

    assert unwrapped(view) == []
  end

  test "the option dialog, with price modifiers", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings/options")
    render_click(view, "show_add_modal")

    render_change(view, "validate_form", %{
      "option" => %{"label" => "Size", "key" => "size", "type" => "select"}
    })

    render_click(view, "toggle_affects_price")

    assert has_element?(view, "label.whitespace-normal input[name='option[allow_override]']")
    assert unwrapped(view) == []
  end
end
