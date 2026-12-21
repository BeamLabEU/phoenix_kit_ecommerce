defmodule PhoenixKitEcommerce.Web.SettingsAttachGuestOrdersTest do
  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_attach_guest_orders", "true", "shop")
    end)

    %{conn: put_test_scope(conn, fake_scope())}
  end

  test "the checkbox switches attaching earlier guest orders off and on", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings")
    box = "#toggle-shop-attach-guest-orders"

    assert has_element?(view, box <> "[checked]")

    view |> element(box) |> render_click()

    refute has_element?(view, box <> "[checked]")
    refute Shop.attach_guest_orders?()
    row = assert_activity_logged("shop.guest_order_attach_changed")
    assert row.metadata["attach_guest_orders"] == false

    view |> element(box) |> render_click()

    assert Shop.attach_guest_orders?()
  end
end
