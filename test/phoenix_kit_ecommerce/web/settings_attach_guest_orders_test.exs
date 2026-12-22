defmodule PhoenixKitEcommerce.Web.SettingsAttachGuestOrdersTest do
  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitEcommerce, as: Shop

  setup %{conn: conn} do
    %{conn: put_test_scope(conn, fake_scope())}
  end

  test "the checkbox, off as installed, switches attaching earlier guest orders", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/settings")
    box = "#toggle-shop-attach-guest-orders"

    refute has_element?(view, box <> "[checked]")

    view |> element(box) |> render_click()

    assert has_element?(view, box <> "[checked]")
    assert Shop.attach_guest_orders?()
    row = assert_activity_logged("shop.guest_order_attach_changed")
    assert row.metadata["attach_guest_orders"] == true

    view |> element(box) |> render_click()

    refute Shop.attach_guest_orders?()
  end
end
