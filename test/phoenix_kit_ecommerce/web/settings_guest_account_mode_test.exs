defmodule PhoenixKitEcommerce.Web.SettingsGuestAccountModeTest do
  @moduledoc "Admin Settings page: the \"Create a guest's account only when they ask\" switch."

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  @settings_path "/en/admin/shop/settings"
  @toggle "#toggle-shop-guest-account-opt-in"

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      Settings.update_boolean_setting("allow_registration", true)
    end)

    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  test "the switch flips the mode and is audited", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)

    refute has_element?(view, @toggle <> "[checked]")
    assert Shop.guest_account_mode() == :always

    view |> element(@toggle) |> render_click()

    assert Shop.guest_account_mode() == :opt_in
    assert has_element?(view, @toggle <> "[checked]")

    row = assert_activity_logged("shop.guest_account_mode_changed")
    assert row.metadata["guest_account_mode"] == "opt_in"

    view |> element(@toggle) |> render_click()

    assert Shop.guest_account_mode() == :always
  end

  test "warns that with sign-in links off no guest gets an account, in either mode", %{conn: conn} do
    for mode <- ["always", "opt_in"] do
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      Settings.update_setting_with_module("shop_guest_account_mode", mode, "shop")
      {:ok, view, _html} = live(conn, @settings_path)
      refute has_element?(view, "#shop-guest-account-magic-link-off")

      Settings.update_boolean_setting("magic_link_login_enabled", false)
      {:ok, view, _html} = live(conn, @settings_path)
      assert has_element?(view, "#shop-guest-account-magic-link-off")
    end
  end

  test "warns that with registration closed no guest gets an account, in either mode",
       %{conn: conn} do
    for mode <- ["always", "opt_in"] do
      Settings.update_boolean_setting("allow_registration", true)
      Settings.update_setting_with_module("shop_guest_account_mode", mode, "shop")
      {:ok, view, _html} = live(conn, @settings_path)
      refute has_element?(view, "#shop-guest-account-registration-closed")

      Settings.update_boolean_setting("allow_registration", false)
      {:ok, view, _html} = live(conn, @settings_path)
      assert has_element?(view, "#shop-guest-account-registration-closed")
      refute has_element?(view, "#shop-guest-account-magic-link-off")
    end
  end

  test "the help text no longer says the account is created before the address is proven",
       %{conn: conn} do
    {:ok, _view, html} = live(conn, @settings_path)

    refute html =~ "before the address is proven"
    assert html =~ "only when the buyer uses that link"
  end

  test "a caller without manage_settings cannot flip it", %{conn: conn} do
    conn =
      put_test_scope(
        conn,
        fake_scope(permissions: ["shop", "shop.manage_catalog"], roles: ["Employee"])
      )

    {:ok, view, _html} = live_narrowed(conn, @settings_path)

    view |> element(@toggle) |> render_click()

    assert Shop.guest_account_mode() == :always
    refute_activity_logged("shop.guest_account_mode_changed")
  end
end
