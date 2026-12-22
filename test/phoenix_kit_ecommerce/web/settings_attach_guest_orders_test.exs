defmodule PhoenixKitEcommerce.Web.SettingsAttachGuestOrdersTest do
  @moduledoc "The shop settings switch for attaching earlier guest orders."

  use PhoenixKitEcommerce.LiveCase, async: false

  import PhoenixKitEcommerce.ActivityLogAssertions

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  @settings_path "/en/admin/shop/settings"
  @box "#toggle-shop-attach-guest-orders"

  setup %{conn: conn} do
    %{conn: put_test_scope(conn, fake_scope())}
  end

  @tag :needs_email_proof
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

  test "on a core without email proofs it is disabled and writes nothing", %{conn: conn} do
    Application.put_env(:phoenix_kit_ecommerce, :core_email_proof, false)
    on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :core_email_proof) end)

    {:ok, view, html} = live(conn, @settings_path)

    assert has_element?(view, @box <> "[disabled]")
    refute has_element?(view, @box <> "[checked]")
    assert html =~ "Needs a newer PhoenixKit"

    render_hook(view, "toggle_attach_guest_orders", %{})

    assert Settings.get_setting("shop_attach_guest_orders") == nil
    refute_activity_logged("shop.guest_order_attach_changed")
  end
end
