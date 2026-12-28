defmodule PhoenixKitEcommerce.Web.SettingsAttachGuestOrdersTest do
  @moduledoc "The shop settings switch for attaching earlier guest orders."

  use PhoenixKitEcommerce.LiveCase, async: false

  import PhoenixKitEcommerce.ActivityLogAssertions

  alias PhoenixKitEcommerce, as: Shop

  @settings_path "/en/admin/shop/settings"
  @box "#toggle-shop-attach-guest-orders"

  setup %{conn: conn} do
    %{conn: put_test_scope(conn, fake_scope())}
  end

  test "the checkbox, on as installed, switches attaching earlier guest orders", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)

    assert has_element?(view, @box <> "[checked]")
    refute has_element?(view, @box <> "[disabled]")

    view |> element(@box) |> render_click()

    refute has_element?(view, @box <> "[checked]")
    refute Shop.attach_guest_orders?()
    row = assert_activity_logged("shop.guest_order_attach_changed")
    assert row.metadata["attach_guest_orders"] == false

    view |> element(@box) |> render_click()

    assert Shop.attach_guest_orders?()
  end
end
