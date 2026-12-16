defmodule PhoenixKitEcommerce.Web.SettingsCartBarTest do
  @moduledoc """
  Admin Settings page: the switch for the storefront's Shop/Cart bar
  (`shop_show_cart_bar`), default on and gated on `shop.manage_settings`,
  and its reader `Helpers.cart_bar_enabled?/0`.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce.Web.Helpers

  @path "/en/admin/shop/settings"
  @key "shop_show_cart_bar"
  @toggle "#toggle-shop-show-cart-bar"

  setup %{conn: conn} do
    on_exit(fn ->
      {:ok, _} = Settings.update_setting(@key, "true")
      PhoenixKit.Cache.invalidate(:settings, @key)
    end)

    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  test "clicking it turns the bar off and on and writes the audit row", %{conn: conn} do
    {:ok, view, _html} = live(conn, @path)
    assert has_element?(view, "#{@toggle}[checked]")

    view |> element(@toggle) |> render_click()

    assert Settings.get_setting(@key) == "false"
    refute has_element?(view, "#{@toggle}[checked]")

    row = assert_activity_logged("shop.cart_bar_changed")
    assert row.metadata["show_cart_bar"] == false

    view |> element(@toggle) |> render_click()

    assert Settings.get_setting(@key) == "true"
    assert has_element?(view, "#{@toggle}[checked]")
  end

  test "is refused without the settings capability", %{conn: conn} do
    conn = put_test_scope(conn, fake_scope(permissions: ["shop", "shop.manage_catalog"]))
    {:ok, view, _html} = live_narrowed(conn, @path)

    html = render_click(element(view, @toggle))

    assert html =~ "permission"
    refute Settings.get_setting(@key) == "false"
    refute_activity_logged("shop.cart_bar_changed")
  end

  test "only an explicit \"false\" hides the bar" do
    for {stored, expected} <- [{"false", false}, {"true", true}, {"no", true}, {"", true}] do
      {:ok, _} = Settings.update_setting(@key, stored)
      PhoenixKit.Cache.invalidate(:settings, @key)
      assert Helpers.cart_bar_enabled?() == expected, "stored #{inspect(stored)}"
    end
  end
end
