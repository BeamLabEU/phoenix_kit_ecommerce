defmodule PhoenixKitEcommerce.Web.SettingsApiCartPruneTest do
  @moduledoc "The opt-in switch for deleting abandoned assistant carts."

  use PhoenixKitEcommerce.LiveCase, async: false

  import PhoenixKitEcommerce.ActivityLogAssertions

  alias PhoenixKitEcommerce.API.CartSettings

  @settings_path "/en/admin/shop/settings"
  @box "#toggle-shop-api-cart-prune"

  setup %{conn: conn} do
    %{conn: put_test_scope(conn, fake_scope())}
  end

  test "the checkbox is off as installed and switches the deletion on and off", %{conn: conn} do
    {:ok, view, html} = live(conn, @settings_path)

    assert has_element?(view, @box)
    refute has_element?(view, @box <> "[checked]")
    assert html =~ "Off by default"
    refute CartSettings.prune_enabled?()

    view |> element(@box) |> render_click()

    assert has_element?(view, @box <> "[checked]")
    assert CartSettings.prune_enabled?()
    row = assert_activity_logged("shop.api_cart_prune_changed")
    assert row.metadata["api_cart_prune_enabled"] == true

    view |> element(@box) |> render_click()

    refute has_element?(view, @box <> "[checked]")
    refute CartSettings.prune_enabled?()
  end
end
