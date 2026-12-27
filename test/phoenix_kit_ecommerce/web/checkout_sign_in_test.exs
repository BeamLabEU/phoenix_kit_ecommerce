defmodule PhoenixKitEcommerce.Web.CheckoutSignInTest do
  @moduledoc """
  The sign-in methods a guest is offered at checkout: only the ones core has on
  for the site (magic link, QR code, OAuth providers, and the methods enabled
  modules declare), each linking to core with a `return_to` back to the
  checkout; and what happens to the cart and the order once the buyer is back
  signed in.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.ModuleRegistry
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.RateLimiter
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.DataCase
  alias PhoenixKitEcommerce.Web.Components.CheckoutSignIn
  alias PhoenixKitWeb.Live.Components.PasskeySignIn
  alias PhoenixKitWeb.Users.Auth, as: UserAuth

  @block "#checkout-sign-in"
  @grid "#checkout-sign-in-methods"
  @qr "#checkout-sign-in a[href*='/users/qr-login']"
  @enabled_key {__MODULE__, :stub_enabled}

  # A module that adds a sign-in method, the way phoenix_kit_smart_id would.
  # Registered for the test; `enabled?/0` and the page list are the test's to
  # flip.
  defmodule StubSignInModule do
    @moduledoc false
    def enabled?,
      do: :persistent_term.get({PhoenixKitEcommerce.Web.CheckoutSignInTest, :stub_enabled}, false)

    def sign_in_methods do
      [
        %{
          id: :stub_eid,
          label: fn -> "Stub eID" end,
          icon: "hero-identification",
          path: "/users/stub-eid/start",
          pages: [:login, :register]
        },
        %{
          id: :stub_register_only,
          label: "Register only",
          path: "/users/stub-register/start",
          pages: [:register]
        },
        %{
          id: :stub_hidden,
          label: "Hidden here",
          path: "/users/stub-hidden/start",
          visible: fn _context -> false end
        }
      ]
    end
  end

  setup %{conn: conn} do
    :ok = ModuleRegistry.register(StubSignInModule)
    :persistent_term.put(@enabled_key, false)

    on_exit(fn ->
      ModuleRegistry.unregister(StubSignInModule)
      :persistent_term.erase(@enabled_key)
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      Settings.update_boolean_setting("qr_login_enabled", false)
      Settings.update_boolean_setting("passkey_login_enabled", false)
      Settings.update_boolean_setting("oauth_enabled", false)
      Settings.update_boolean_setting("oauth_google_enabled", false)
      Settings.update_boolean_setting("oauth_github_enabled", false)
    end)

    # Core's own defaults: magic link on, everything else off.
    Settings.update_boolean_setting("magic_link_login_enabled", true)
    Settings.update_boolean_setting("qr_login_enabled", false)
    Settings.update_boolean_setting("passkey_login_enabled", false)
    Settings.update_boolean_setting("oauth_enabled", false)

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Sign-in Widget"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    session_id = "checkout-sign-in-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    guest = Plug.Test.init_test_session(conn, %{"shop_session_id" => session_id})

    {:ok, guest: guest, session_id: session_id, cart: cart, product: product}
  end

  # The block comes from core's `PhoenixKit.SignInOptions`.
  if CheckoutSignIn.available?() do
    describe "which methods are offered" do
      test "only the built-in methods that are on", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, @grid)

        Settings.update_boolean_setting("magic_link_login_enabled", true)
        {:ok, view, _html} = live(conn, "/checkout")
        assert has_element?(view, "#{@block} #login-magic-link")
        refute has_element?(view, @qr)

        Settings.update_boolean_setting("qr_login_enabled", true)
        {:ok, view, _html} = live(conn, "/checkout")
        assert has_element?(view, "#{@block} #login-magic-link")
        assert has_element?(view, @qr)

        Settings.update_boolean_setting("magic_link_login_enabled", false)
        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, "#{@block} #login-magic-link")
        assert has_element?(view, @qr)
      end

      test "an OAuth provider is offered only while it is on and configured", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, "#{@block} a[href*='/users/auth/google']")

        configure_google!()
        {:ok, view, _html} = live(conn, "/checkout")
        assert has_element?(view, "#{@block} a[href*='/users/auth/google']")
        refute has_element?(view, "#{@block} a[href*='/users/auth/github']")

        Settings.update_boolean_setting("oauth_google_enabled", false)
        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, @grid)
      end

      test "a module's method is picked up while the module is enabled", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)

        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, "#sign-in-method-stub_eid")

        :persistent_term.put(@enabled_key, true)
        {:ok, view, _html} = live(conn, "/checkout")

        assert has_element?(view, "#{@block} #sign-in-method-stub_eid", "Stub eID")
        assert render(view) =~ ~s(href="/users/stub-eid/start?return_to=%2Fcheckout")
        # Not for this page, or hidden by its own `visible` check.
        refute has_element?(view, "#sign-in-method-stub_register_only")
        refute has_element?(view, "#sign-in-method-stub_hidden")

        :persistent_term.put(@enabled_key, false)
        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, @grid)
      end

      test "the passkey is offered while it is on, on the site's own host", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        own_host!()

        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, "#checkout-sign-in-methods-passkey")

        Settings.update_boolean_setting("passkey_login_enabled", true)
        {:ok, view, _html} = live(conn, "/checkout")

        assert has_element?(
                 view,
                 "#{@block} #checkout-sign-in-methods-passkey [data-passkey-sign-in]"
               )
      end

      test "no passkey on a host the passkeys do not belong to", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        Settings.update_boolean_setting("passkey_login_enabled", true)
        site_url!("https://shop.example.org")

        {:ok, view, _html} = live(conn, "/checkout")
        refute has_element?(view, "#checkout-sign-in-methods-passkey")
        refute has_element?(view, @grid)
      end

      test "the passkey is limited by the visitor's address", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        Settings.update_boolean_setting("passkey_login_enabled", true)
        own_host!()

        Enum.find_value(1..500, fn _ ->
          match?(
            {:error, :rate_limit_exceeded},
            RateLimiter.check_passkey_login_rate_limit("198.51.100.77")
          )
        end) || flunk("core's per-IP passkey limit was never reached")

        peer = %{address: {198, 51, 100, 77}, port: 443, ssl_cert: nil}
        {:ok, view, _html} = live(Plug.Test.put_peer_data(conn, peer), "/checkout")

        # The address `for_page/2` read at mount reaches core's component.
        view
        |> element("#checkout-sign-in-methods-passkey")
        |> render_hook("passkey_sign_in", %{})

        assert render(view) =~ "Too many attempts"

        {:ok, other, _html} = live(conn, "/checkout")

        other
        |> element("#checkout-sign-in-methods-passkey")
        |> render_hook("passkey_sign_in", %{})

        refute render(other) =~ "Too many attempts"
      end

      test "the passkey component is handed the checkout as its return_to", %{guest: conn} do
        Settings.update_boolean_setting("magic_link_login_enabled", false)
        Settings.update_boolean_setting("passkey_login_enabled", true)
        own_host!()

        {:ok, view, _html} = live(conn, "/checkout")
        assert component_assigns(view, PasskeySignIn).return_to == "/checkout"

        in_two_languages!()
        {:ok, view, _html} = live(put_test_locale(conn, "et"), "/checkout")
        assert component_assigns(view, PasskeySignIn).return_to == "/et/checkout"
      end

      test "a signed-in buyer is offered nothing", %{conn: conn} do
        user = DataCase.fixture_user()
        {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
        {:ok, _cart} = Shop.add_to_cart(cart, digital_product(), 1)
        :persistent_term.put(@enabled_key, true)

        conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
        {:ok, view, _html} = live(conn, "/checkout")

        refute has_element?(view, @block)
        refute has_element?(view, "#checkout-guest-notice")
      end
    end

    describe "return_to" do
      test "every button brings the buyer back to the checkout", %{guest: conn} do
        Settings.update_boolean_setting("qr_login_enabled", true)
        configure_google!()
        :persistent_term.put(@enabled_key, true)

        {:ok, view, _html} = live(conn, "/checkout")

        for selector <- [
              "#{@block} #login-magic-link",
              @qr,
              "#checkout-sign-in-password",
              "#{@block} a[href*='/users/auth/google']",
              "#sign-in-method-stub_eid"
            ] do
          [href] = view |> element(selector) |> render() |> hrefs()
          assert href =~ "return_to=%2Fcheckout", "#{selector}: #{href}"

          %URI{query: query} = URI.parse(href)
          assert Routes.local_path?(URI.decode_query(query)["return_to"])
        end
      end
    end

    describe "translations" do
      @options struct!(PhoenixKit.SignInOptions, page: :login, magic_link?: true, qr_code?: true)

      test "every locale of the module translates the block's own text" do
        on_exit(fn -> Gettext.put_locale(PhoenixKitEcommerce.Gettext, "en") end)

        english = render_component(&CheckoutSignIn.sign_in_options/1, options: @options)
        assert english =~ "Already have an account?"

        for locale <- ~w(et ru uk de fr) do
          Gettext.put_locale(PhoenixKitEcommerce.Gettext, locale)
          html = render_component(&CheckoutSignIn.sign_in_options/1, options: @options)

          for text <- [
                "Already have an account?",
                "Sign in to check out with your account",
                "Log in with your email and password"
              ] do
            refute html =~ text, "#{locale}: #{text} is not translated"
          end
        end
      end
    end
  end

  # Core without `PhoenixKit.SignInOptions` (below the 3.14.1 floor): only the password
  # link is drawn and the checkout is otherwise the same.
  unless CheckoutSignIn.available?() do
    describe "on a core without sign-in options" do
      test "nothing is offered and the guest checkout works", %{guest: conn} do
        {:ok, view, _html} = live(conn, "/checkout")

        refute has_element?(view, @grid)
        assert has_element?(view, "#{@block} #checkout-sign-in-password")
        assert has_element?(view, "#checkout-guest-notice")
        assert CheckoutSignIn.options(%Phoenix.LiveView.Socket{}, true) == nil
      end
    end
  end

  describe "the password link" do
    test "is there when no other method is on", %{guest: conn} do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      {:ok, view, html} = live(conn, "/checkout")

      refute has_element?(view, @grid)
      assert html =~ "Already have an account?"
      assert has_element?(view, "#{@block} a#checkout-sign-in-password")

      [href] = view |> element("#checkout-sign-in-password") |> render() |> hrefs()
      assert href =~ "/users/log-in"
      assert href =~ "return_to=%2Fcheckout"
      # The guest path is untouched.
      assert has_element?(view, "#checkout-guest-notice")
    end

    test "carries the page's language into return_to", %{guest: conn} do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      in_two_languages!()

      {:ok, view, _html} = live(put_test_locale(conn, "et"), "/checkout")

      [href] = view |> element("#checkout-sign-in-password") |> render() |> hrefs()
      assert URI.decode_query(URI.parse(href).query)["return_to"] == "/et/checkout"
    end

    test "a signed-in buyer gets none", %{conn: conn} do
      user = DataCase.fixture_user()
      {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
      {:ok, _cart} = Shop.add_to_cart(cart, digital_product(), 1)

      conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, @block)
    end
  end

  describe "the buyer comes back signed in" do
    test "core's log-in merges the guest cart and lands on the checkout", ctx do
      %{conn: conn, session_id: session_id, cart: cart} = ctx
      user = DataCase.fixture_user()

      # What every method ends in: the OAuth callback, a module's controller,
      # the magic link, the QR hand-off.
      conn =
        conn
        |> Plug.Test.init_test_session(%{"shop_session_id" => session_id})
        |> Phoenix.Controller.fetch_flash()
        |> UserAuth.log_in_user(user, %{"return_to" => "/checkout"})

      assert redirected_to(conn) =~ "/checkout"

      cart = Shop.get_cart(cart.uuid)
      assert cart.user_uuid == user.uuid
      assert [_line] = cart.items
    end

    test "the order is the signed-in account's", %{conn: conn, session_id: session_id, cart: cart} do
      user = DataCase.fixture_user()
      {:ok, _merged} = Shop.merge_guest_cart(session_id, user)

      conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))
      # An empty cart would have sent the buyer back to /cart: the merged one is here.
      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, @block)

      billing = complete_billing("EE", "sign-in")
      view |> form("#checkout-billing-form", billing: billing) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      view |> element("button[phx-click='confirm_order']") |> render_click()

      {path, _flash} = assert_redirect(view)
      [uuid] = Regex.run(~r{/checkout/complete/([0-9a-f-]+)}, path, capture: :all_but_first)

      order = Billing.get_order(uuid)
      assert order.user_uuid == user.uuid
      assert Shop.get_cart(cart.uuid).user_uuid == user.uuid
    end
  end

  # The host the test endpoint serves, as the site's own: core offers a passkey
  # only there.
  defp own_host!, do: site_url!("http://www.example.com")

  defp site_url!(url) do
    original = Settings.get_setting("site_url", "")
    Settings.update_setting("site_url", url)
    on_exit(fn -> Settings.update_setting("site_url", original) end)
  end

  defp in_two_languages! do
    Settings.update_setting("languages_enabled", "true")

    Settings.update_json_setting("languages_config", %{
      "languages" => [
        %{"code" => "en", "name" => "English", "is_enabled" => true, "is_default" => true},
        %{"code" => "et", "name" => "Eesti", "is_enabled" => true, "is_default" => false}
      ]
    })

    on_exit(fn ->
      Settings.update_setting("languages_enabled", "false")
      Settings.update_json_setting("languages_config", %{"languages" => []})
    end)
  end

  # The assigns of a live component of `module` on the page. Reads the view's
  # state, so it follows the LiveView internals; used for what the page
  # hands the component and the HTML does not show.
  defp component_assigns(view, module) do
    {components, _ids, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(components, fn {_cid, {mod, _id, assigns, _private, _prints}} ->
      if mod == module, do: assigns
    end)
  end

  defp hrefs(html) do
    ~r/href="([^"]+)"/ |> Regex.scan(html, capture: :all_but_first) |> List.flatten()
  end

  defp configure_google! do
    Settings.update_boolean_setting("oauth_enabled", true)
    Settings.update_boolean_setting("oauth_google_enabled", true)
    Settings.update_setting("oauth_google_client_id", "client-id")
    Settings.update_setting("oauth_google_client_secret", "client-secret")
  end

  defp digital_product do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Signed-in Widget"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    product
  end
end
