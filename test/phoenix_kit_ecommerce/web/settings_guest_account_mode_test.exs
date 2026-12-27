defmodule PhoenixKitEcommerce.Web.SettingsGuestAccountModeTest do
  @moduledoc "Admin Settings page: the guest-account mode, two radio choices."

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  @settings_path "/en/admin/shop/settings"
  @always "#shop-guest-account-mode-always"
  @opt_in "#shop-guest-account-mode-opt-in"

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      Settings.update_boolean_setting("allow_registration", true)
    end)

    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  test "each choice sets its mode and is audited", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)

    assert has_element?(view, @always <> "[checked]")
    refute has_element?(view, @opt_in <> "[checked]")
    assert Shop.guest_account_mode() == :always

    view |> element(@opt_in) |> render_click()

    assert Shop.guest_account_mode() == :opt_in
    assert has_element?(view, @opt_in <> "[checked]")
    refute has_element?(view, @always <> "[checked]")

    row = assert_activity_logged("shop.guest_account_mode_changed")
    assert row.metadata["guest_account_mode"] == "opt_in"

    # Choosing the mode already set changes and logs nothing.
    view |> element(@opt_in) |> render_click()
    assert Shop.guest_account_mode() == :opt_in
    # Still the one row: the helper flunks on a second.
    assert_activity_logged("shop.guest_account_mode_changed")

    view |> element(@always) |> render_click()

    assert Shop.guest_account_mode() == :always
  end

  # A failed save leaves the clicked radio selected in the browser unless the
  # input is rendered anew: every error flash bumps the click-saved inputs'
  # ids, so they are replaced and show the stored mode again.
  test "after a failed save the click-saved inputs are rendered under new ids", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)
    assert has_element?(view, @always <> "[checked]")

    # Any error flash on the page (here a malformed name-prefix save).
    render_click(view, "save_name_prefixes", %{})

    refute has_element?(view, @always)
    assert has_element?(view, @always <> "-r1[checked]")
    refute has_element?(view, @opt_in <> "-r1[checked]")
    assert has_element?(view, "#toggle-shop-require-phone-r1")

    # Every click-saved input, the `setting_toggle` rows included.
    ids =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("input[type=checkbox][phx-click], input[type=radio][phx-click]")
      |> LazyHTML.attribute("id")

    assert length(ids) > 30
    assert ids == Enum.uniq(ids)
    assert Enum.reject(ids, &String.ends_with?(&1, "-r1")) == []

    # A second failure moves them on again.
    render_click(view, "save_name_prefixes", %{})
    assert has_element?(view, @always <> "-r2[checked]")
  end

  test "an unknown mode is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)
    render_click(view, "set_guest_account_mode", %{"mode" => "sometimes"})

    assert Shop.guest_account_mode() == :always
    refute_activity_logged("shop.guest_account_mode_changed")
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

    view |> element(@opt_in) |> render_click()

    assert Shop.guest_account_mode() == :always
    refute_activity_logged("shop.guest_account_mode_changed")
  end
end
