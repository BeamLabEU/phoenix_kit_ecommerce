defmodule PhoenixKitEcommerce.Web.CheckoutTaxCountryTest do
  @moduledoc """
  Tax needs the buyer's country. A signed-in buyer whose saved profile has none,
  paying with a method that asks for no billing details, used to pay no tax at
  all: the checkout skipped the billing step and the conversion, with no
  country anywhere, charged zero.

  The checkout page now asks for the country whenever the buyer's own details
  lack it. A conversion that reaches the context without one takes the shop's
  `shop_default_tax_country`, then the company country, and refuses with
  `{:billing_incomplete, ["country"]}` when neither says anything.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  import Ecto.Query

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.DataCase
  alias PhoenixKitEcommerce.Test.FakeOnlinePayment
  alias PhoenixKitEcommerce.Test.FakeProviders
  alias PhoenixKitEcommerce.Test.Repo, as: TestRepo
  alias PhoenixKitEcommerce.Web.Helpers

  @form "#checkout-billing-form"
  @confirm "button[phx-click='confirm_order']"
  @country_error "label.select-error #checkout-billing-country"
  # Two spaces: the column holds two characters, and more are cut off.
  @blanks [nil, "", "  "]

  setup do
    previous =
      for key <- ~w(billing_tax_enabled billing_default_tax_rate),
          do: {key, Settings.get_setting(key, "")}

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> Settings.update_setting(key, value) end)
    end)

    Settings.update_setting("billing_tax_enabled", "true")
    Settings.update_setting("billing_default_tax_rate", "20")
    :ok
  end

  describe "the conversion, without a country from the buyer or the shop" do
    for blank <- @blanks do
      test "refuses a saved profile whose country is #{inspect(blank)}" do
        %{cart: cart, user: user} = account_cart()
        profile = profile(user, country: unquote(blank))

        assert {:error, {:billing_incomplete, ["country"]}} =
                 Shop.check_billing_completeness(cart, billing_profile_uuid: profile.uuid)

        assert {:error, {:billing_incomplete, ["country"]}} =
                 Shop.convert_cart_to_order(cart,
                   billing_profile_uuid: profile.uuid,
                   user_uuid: user.uuid
                 )

        assert Shop.get_cart!(cart.uuid).status == "active"
      end

      test "refuses billing details whose country is #{inspect(blank)}" do
        %{cart: cart, user: user} = account_cart()

        assert {:error, {:billing_incomplete, ["country"]}} =
                 Shop.convert_cart_to_order(cart,
                   billing_data: complete_billing(unquote(blank)),
                   user_uuid: user.uuid
                 )
      end
    end

    test "a cart row holding a blank country counts as having none" do
      for blank <- ["", "  "] do
        %{cart: cart, user: user} = account_cart()
        profile = profile(user, country: nil)
        set_cart_country(cart, blank)

        assert {:error, {:billing_incomplete, ["country"]}} =
                 Shop.convert_cart_to_order(Shop.get_cart!(cart.uuid),
                   billing_profile_uuid: profile.uuid,
                   user_uuid: user.uuid
                 )
      end
    end

    test "asks nothing while tax is off" do
      Settings.update_setting("billing_tax_enabled", "false")
      configure(company: "FR")
      %{cart: cart, user: user} = account_cart()
      profile = profile(user, country: nil)

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )

      assert Decimal.equal?(order.tax_amount, 0)
      assert is_nil(order.metadata["shipping_country"])
    end

    test "asks nothing for goods that carry no tax" do
      %{cart: cart, user: user} = account_cart(product: [taxable: false])
      profile = profile(user, country: nil)

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )

      assert Decimal.equal?(order.tax_amount, 0)
    end
  end

  describe "the conversion, with a country from the shop's own settings" do
    for {label, settings, expected} <- [
          {"the default tax country", [default: "DE"], "DE"},
          {"the company country", [company: "fr"], "FR"},
          {"the default tax country before the company", [default: "DE", company: "FR"], "DE"}
        ] do
      test "taxes by #{label}" do
        configure(unquote(settings))
        %{cart: cart, user: user} = account_cart()
        profile = profile(user, country: "")

        assert {:ok, preview} =
                 Shop.preview_checkout_totals(cart, billing_profile_uuid: profile.uuid)

        assert {:ok, order} =
                 Shop.convert_cart_to_order(preview,
                   billing_profile_uuid: profile.uuid,
                   user_uuid: user.uuid
                 )

        assert Decimal.equal?(order.tax_amount, Decimal.new("2.00"))
        assert Decimal.equal?(order.total, Decimal.new("12.00"))
        assert Decimal.equal?(preview.total, order.total)
        assert order.metadata["shipping_country"] == unquote(expected)
      end
    end

    test "a company country that names no country says nothing" do
      configure(company: "Atlantis")
      %{cart: cart, user: user} = account_cart()
      profile = profile(user, country: nil)

      assert {:error, {:billing_incomplete, ["country"]}} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )
    end
  end

  # A pickup asks who is buying, a country included, so the shop's settings
  # never stand in for the buyer there.
  describe "a pickup cart with tax on" do
    test "is taxed with the country of the details" do
      %{cart: cart, user: user} = pickup_cart()

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart,
                 billing_data: complete_billing("FR"),
                 user_uuid: user.uuid
               )

      assert Decimal.equal?(order.tax_amount, Decimal.new("2.00"))
      assert Decimal.equal?(order.total, Decimal.new("17.00"))
    end

    test "still refuses a profile without a country, whatever the shop has set" do
      configure(default: "DE", company: "FR")
      %{cart: cart, user: user} = pickup_cart()
      profile = profile(user, country: nil)

      assert {:error, {:billing_incomplete, ["country"]}} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )
    end
  end

  # What the shop fills in is for the order it is placing, and for no other:
  # left on the cart it would choose the delivery methods for the buyer, who
  # has no page to take it back on.
  describe "a country the shop fills in" do
    for {label, settings} <- [
          {"the default tax country", [default: "DE"]},
          {"the company country", [company: "DE"]}
        ] do
      test "prices a preview by #{label} without writing it on the cart" do
        configure(unquote(settings))
        %{cart: cart, user: user} = account_cart()
        profile = profile(user, country: nil)

        assert {:ok, priced} =
                 Shop.preview_checkout_totals(cart, billing_profile_uuid: profile.uuid)

        assert Decimal.equal?(priced.tax_amount, Decimal.new("2.00"))
        assert Decimal.equal?(priced.total, Decimal.new("12.00"))
        assert is_nil(priced.shipping_country)

        stored = Shop.get_cart!(cart.uuid)
        assert is_nil(stored.shipping_country)
        assert Decimal.equal?(stored.tax_amount, 0)
      end

      # A cart that ships is ordered with the buyer's own country or not at all.
      test "is not #{label} for a cart that ships" do
        configure(unquote(settings))
        %{cart: cart, user: user, method: method} = delivery_cart(taxable: true)
        profile = profile(user, country: nil)

        assert {:ok, priced} =
                 Shop.preview_checkout_totals(cart, billing_profile_uuid: profile.uuid)

        assert Decimal.equal?(priced.tax_amount, 0)
        assert_delivery_untouched(priced, method)
        assert_delivery_untouched(Shop.get_cart!(cart.uuid), method)

        assert {:error, {:billing_incomplete, missing}} =
                 Shop.convert_cart_to_order(cart,
                   billing_profile_uuid: profile.uuid,
                   user_uuid: user.uuid
                 )

        assert "country" in missing
      end
    end

    # The address check takes any text for a country, so this is the one order
    # that ships and reaches the shop's answer without one.
    test "does not stand for a code that names no country on a delivered order" do
      configure(company: "FR")
      %{cart: cart, user: user, method: method} = delivery_cart(taxable: true)

      assert {:error, {:billing_incomplete, ["country"]}} =
               Shop.convert_cart_to_order(cart,
                 billing_data: complete_billing("E1"),
                 user_uuid: user.uuid
               )

      assert_delivery_untouched(Shop.get_cart!(cart.uuid), method)
    end

    test "is not left behind by a conversion refused after it was applied" do
      configure(company: "DE")
      billing_less_option()
      second_option()
      %{cart: cart, user: user} = account_cart()
      profile = profile(user, country: nil)

      assert {:error, :payment_option_required} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid,
                 require_payment_option: true
               )

      stored = Shop.get_cart!(cart.uuid)
      assert stored.status == "active"
      assert is_nil(stored.shipping_country)
      assert Decimal.equal?(stored.tax_amount, 0)
    end

    test "does not lock the delivery when something taxable joins an open review", %{conn: conn} do
      configure(company: "DE")
      %{conn: conn, cart: cart, user: user, method: method} = delivery_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @confirm)

      {:ok, _cart} = Shop.add_to_cart(Shop.get_cart!(cart.uuid), product([]), 1)

      assert has_element?(view, @country_error)
      assert_delivery_untouched(Shop.get_cart!(cart.uuid), method)

      {:ok, _cart_page, html} = live(conn, "/cart")
      assert html =~ method.name
    end

    test "does not take the delivery away from a review while tax is off", %{conn: conn} do
      Settings.update_setting("billing_tax_enabled", "false")
      configure(default: "DE")
      %{conn: conn, cart: cart, user: user, method: method} = delivery_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @confirm)
      assert_delivery_untouched(Shop.get_cart!(cart.uuid), method)
    end

    test "is not written when the profile is deleted under an open review", %{conn: conn} do
      configure(company: "DE")
      %{conn: conn, cart: cart, user: user} = account_checkout(conn, product: [taxable: false])
      profile = profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @confirm)

      TestRepo.delete!(profile)
      {:ok, _cart} = Shop.add_to_cart(Shop.get_cart!(cart.uuid), product([]), 1)
      render(view)

      assert is_nil(Shop.get_cart!(cart.uuid).shipping_country)
    end
  end

  # The owner check answers for such a profile, as it did before tax asked for
  # a country: the answer must not say what somebody else's profile holds.
  describe "a billing profile that is not this checkout's" do
    test "an unknown one is not reported as a missing country" do
      %{cart: cart, user: user} = account_cart()
      opts = [billing_profile_uuid: Ecto.UUID.generate()]

      assert :ok = Shop.check_billing_completeness(cart, opts)

      assert {:error, :billing_profile_not_owned} =
               Shop.convert_cart_to_order(cart, opts ++ [user_uuid: user.uuid])
    end

    test "another buyer's is not reported as a missing country" do
      %{cart: cart, user: user} = account_cart()
      other = profile(DataCase.fixture_user(), country: nil)

      assert {:error, :billing_profile_not_owned} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: other.uuid,
                 user_uuid: user.uuid
               )
    end
  end

  describe "a billing profile on a cart that is still a guest's" do
    test "of the signed-in buyer is theirs, and its missing country is reported" do
      user = DataCase.fixture_user()
      {:ok, cart} = Shop.create_cart(session_id: "guest-#{System.unique_integer([:positive])}")
      {:ok, cart} = Shop.add_to_cart(cart, product([]), 1)
      profile = profile(user, country: nil)

      assert {:error, {:billing_incomplete, ["country"]}} =
               Shop.convert_cart_to_order(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )
    end
  end

  # A code nothing can be looked up by (`E1`) is no country. Passed as one by
  # the address check, it left the delivery method with nothing to test its
  # countries against.
  describe "a delivered order with a country code that means nothing, tax off" do
    test "is refused, from a saved profile and from typed details" do
      Settings.update_setting("billing_tax_enabled", "false")
      %{cart: cart, user: user} = delivery_cart([])
      profile = user |> profile(country: "E1") |> with_address()

      for billing <- [
            [billing_profile_uuid: profile.uuid],
            [billing_data: complete_billing("E1")]
          ] do
        assert {:error, {:billing_incomplete, ["country"]}} =
                 Shop.convert_cart_to_order(cart, billing ++ [user_uuid: user.uuid])
      end

      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "is not placed by the page, which takes the country chosen", %{conn: conn} do
      Settings.update_setting("billing_tax_enabled", "false")
      %{conn: conn, cart: cart, user: user} = delivery_checkout(conn)
      user |> profile(country: "E1") |> with_address()
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      html = view |> element(@confirm) |> render_click()

      assert has_element?(view, @form)
      assert html =~ "complete the billing address"
      assert has_element?(view, @country_error)
      assert Shop.get_cart!(cart.uuid).status == "active"

      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      confirm_order(view)

      order = placed_order(cart)
      assert order.billing_snapshot["country"] == "FR"
      assert Decimal.equal?(order.total, Decimal.new("15.00"))
    end
  end

  describe "the cart row the check reads" do
    # The totals are summed from the lines, so the question whether tax needs a
    # country is too.
    test "a stale subtotal of zero does not let a taxable order out untaxed" do
      %{cart: cart, user: user} = account_cart()
      profile = profile(user, country: nil)

      {1, _} =
        from(c in PhoenixKitEcommerce.Cart, where: c.uuid == ^cart.uuid)
        |> TestRepo.update_all(set: [subtotal: Decimal.new("0")])

      assert {:error, {:billing_incomplete, ["country"]}} =
               Shop.convert_cart_to_order(Shop.get_cart!(cart.uuid),
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )
    end

    test "a blank country on the row is taxed like none" do
      for blank <- ["", "  "] do
        %{cart: cart} = account_cart()
        set_cart_country(cart, blank)

        {:ok, cart} = Shop.add_to_cart(Shop.get_cart!(cart.uuid), product([]), 1)

        assert Decimal.equal?(cart.tax_amount, 0)
      end
    end

    test "a missing phone and a missing country are reported together" do
      Settings.update_setting_with_module("shop_require_phone_at_checkout", "true", "shop")
      %{cart: cart, user: user} = account_cart()
      profile = profile(user, country: nil)

      assert {:error, {:billing_incomplete, ["phone", "country"]}} =
               Shop.check_billing_completeness(cart,
                 billing_profile_uuid: profile.uuid,
                 user_uuid: user.uuid
               )
    end
  end

  describe "the checkout page" do
    for blank <- @blanks do
      test "asks for the country a saved profile does not have (#{inspect(blank)})", %{
        conn: conn
      } do
        %{conn: conn, cart: cart, user: user} = account_checkout(conn)
        profile = profile(user, country: unquote(blank))
        billing_less_option()

        {:ok, view, html} = live(conn, "/checkout")

        assert has_element?(view, @form)
        assert has_element?(view, @country_error)
        refute has_element?(view, @confirm)
        assert html =~ "needed to calculate the tax"

        view |> form(@form, billing: %{country: "FR"}) |> render_change()
        view |> element("button[phx-click='proceed_to_review']") |> render_click()

        assert has_element?(view, @confirm)
        assert_total(view, cart, "12.00")
        assert has_element?(view, "#checkout-review-change-billing")

        confirm_order(view)

        order = placed_order(cart)
        assert Decimal.equal?(order.total, Decimal.new("12.00"))
        assert Decimal.equal?(order.tax_amount, Decimal.new("2.00"))
        assert order.billing_snapshot["country"] == "FR"
        # The saved profile is as it was: the country is for this order.
        assert Billing.get_billing_profile(profile.uuid).country == unquote(blank)
      end
    end

    test "asks even when the shop could fill the country in itself", %{conn: conn} do
      configure(default: "DE", company: "FR")
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @form)
      refute has_element?(view, @confirm)
    end

    test "asks again on a second visit, after the first one was priced", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, @confirm)

      {:ok, second, _html} = live(conn, "/checkout")

      assert has_element?(second, @form)
      refute has_element?(second, @confirm)
    end

    test "asks when the profile loses its country in another tab", %{conn: conn} do
      %{conn: conn, cart: cart, user: user} = account_checkout(conn)
      profile = profile(user, country: "FR")
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @confirm)

      set_profile_country(profile, nil)
      view |> element(@confirm) |> render_click()

      assert has_element?(view, @form)
      assert has_element?(view, @country_error)
      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "asks when another tab adds something taxable under an open review", %{conn: conn} do
      %{conn: conn, cart: cart, user: user} = account_checkout(conn, product: [taxable: false])
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @confirm)

      {:ok, _cart} = Shop.add_to_cart(Shop.get_cart!(cart.uuid), product([]), 1)

      assert has_element?(view, @form)
      assert has_element?(view, @country_error)
      refute has_element?(view, @confirm)
    end

    # The shop's fill-in must not stand for the buyer's answer, and a delivered
    # cart still asks for its address where it did.
    test "asks a buyer whose cart ships as well", %{conn: conn} do
      Settings.update_setting_with_module("shop_shipping_skip_mode", "always", "shop")
      %{conn: conn, user: user} = account_checkout(conn, product: [physical: true])
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @country_error)
      assert has_element?(view, "#checkout-billing-address_line1.input-error")
      refute has_element?(view, @confirm)
    end

    test "asks after the buyer switches to a profile without one", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: "FR")
      bare = profile(user, country: nil)
      payment_option(requires_billing_profile: true)

      {:ok, view, _html} = live(conn, "/checkout")
      assert has_element?(view, @confirm)

      view |> element("#checkout-review-change-billing") |> render_click()
      render_click(view, "select_profile", %{"profile_uuid" => bare.uuid})
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      assert has_element?(view, @form)
      assert has_element?(view, @country_error)
      refute has_element?(view, @confirm)
    end

    test "asks again when the buyer goes back to the saved profile", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      view |> element("#checkout-use-saved-billing") |> render_click()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      assert has_element?(view, @country_error)
      refute has_element?(view, @confirm)
    end

    test "asks on the way past the payment step", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      option = billing_less_option()
      second_option()

      {:ok, view, _html} = live(conn, "/checkout")
      render_click(view, "select_payment_option", %{"option_uuid" => option.uuid})
      view |> element("button[phx-click='proceed_to_billing']") |> render_click()

      assert has_element?(view, @form)
      refute has_element?(view, @confirm)
    end

    test "keeps the typed country when the payment option is chosen again", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      option = billing_less_option()
      second_option()

      {:ok, view, _html} = live(conn, "/checkout")
      render_click(view, "select_payment_option", %{"option_uuid" => option.uuid})
      view |> element("button[phx-click='proceed_to_billing']") |> render_click()
      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      view |> element("button[phx-click='back_to_payment']") |> render_click()
      render_click(view, "select_payment_option", %{"option_uuid" => option.uuid})
      view |> element("button[phx-click='proceed_to_billing']") |> render_click()

      assert has_element?(view, "#{@form} select option[value='FR'][selected]")
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "#checkout-review-change-billing")
    end

    test "asks again when the typed country is emptied on the review", %{conn: conn} do
      %{conn: conn, cart: cart, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, @confirm)

      render_change(view, "update_billing", %{"billing" => %{"country" => " "}})
      render_click(view, "confirm_order", %{})

      assert has_element?(view, @country_error)
      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "keeps the billing step when the payment choice is shown again", %{conn: conn} do
      %{conn: conn, cart: cart, user: user} = account_checkout(conn)
      profile(user, country: nil)
      option = billing_less_option()
      {:ok, _} = Billing.update_payment_option(option, %{"active" => false})

      {:ok, view, _html} = live(conn, "/checkout")
      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      # A method appears while the review is open: it has to be picked first.
      billing_less_option()
      {:ok, _cart} = Shop.add_to_cart(Shop.get_cart!(cart.uuid), product([]), 1)
      render(view)
      view |> element("button[phx-click='proceed_to_billing']") |> render_click()

      assert has_element?(view, "#{@form} select option[value='FR'][selected]")
    end

    test "names the address, not the tax, when a delivered cart lacks the country", %{conn: conn} do
      %{conn: conn, user: user} = delivery_checkout(conn, taxable: true)

      user
      |> profile(country: nil)
      |> Ecto.Changeset.change(address_line1: "1 St", city: "Paris", postal_code: "75001")
      |> TestRepo.update!()

      billing_less_option()

      {:ok, view, html} = live(conn, "/checkout")

      assert has_element?(view, @country_error)
      assert html =~ "complete the billing address"
      refute html =~ "needed to calculate the tax"
    end

    test "does not speak of tax when the payment method asks who is paying", %{conn: conn} do
      Settings.update_setting("billing_tax_enabled", "false")
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      payment_option(requires_billing_profile: true)

      {:ok, view, _html} = live(conn, "/checkout")
      html = view |> element(@confirm) |> render_click()

      assert has_element?(view, @country_error)
      refute html =~ "needed to calculate the tax"
    end

    test "goes straight to review with a country on the profile", %{conn: conn} do
      %{conn: conn, cart: cart, user: user} = account_checkout(conn)
      profile(user, country: "FR")
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @confirm)
      refute has_element?(view, @form)
      assert_total(view, cart, "12.00")
    end

    test "goes straight to review while tax is off", %{conn: conn} do
      Settings.update_setting("billing_tax_enabled", "false")
      %{conn: conn, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @confirm)
    end

    test "goes straight to review for goods that carry no tax", %{conn: conn} do
      %{conn: conn, user: user} = account_checkout(conn, product: [taxable: false])
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")

      assert has_element?(view, @confirm)
    end

    test "the payment provider is asked for the total the review showed", %{conn: conn} do
      FakeOnlinePayment.put_result({:ok, %{invoice: %{}, url: "https://pay.example/1"}})
      on_exit(&FakeOnlinePayment.reset/0)

      %{conn: conn, cart: cart, user: user} = account_checkout(conn)
      profile(user, country: nil)
      billing_less_option()

      {:ok, view, _html} = live(conn, "/checkout")
      view |> form(@form, billing: %{country: "FR"}) |> render_change()
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert_total(view, cart, "12.00")

      view |> element(@confirm) |> render_click()
      assert_redirect(view, "https://pay.example/1")

      assert_received {:start_order_payment, order, _opts}
      assert Decimal.equal?(order.total, Decimal.new("12.00"))
      assert Decimal.equal?(order.total, Shop.get_cart!(cart.uuid).total)
    end
  end

  # -- fixtures ---------------------------------------------------------------

  defp account_cart(opts \\ []) do
    user = DataCase.fixture_user()
    {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
    {:ok, cart} = Shop.add_to_cart(cart, product(Keyword.get(opts, :product, [])), 1)

    %{user: user, cart: cart}
  end

  defp pickup_cart do
    %{cart: cart} = data = account_cart(product: [physical: true])

    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Pickup #{System.unique_integer([:positive])}",
        "price" => Decimal.new("5.00"),
        "active" => true,
        "pickup" => true
      })

    {:ok, cart} = Shop.set_cart_shipping(cart, method, nil)

    %{data | cart: cart}
  end

  # A cart that ships, with its method chosen - one that serves France only.
  defp delivery_cart(opts) do
    TestRepo.update_all(PhoenixKitEcommerce.ShippingMethod, set: [active: false])
    taxable? = Keyword.get(opts, :taxable, false)
    %{cart: cart} = data = account_cart(product: [physical: true, taxable: taxable?])

    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "France only #{System.unique_integer([:positive])}",
        "price" => Decimal.new("5.00"),
        "active" => true,
        "countries" => ["FR"]
      })

    {:ok, cart} = Shop.set_cart_shipping(cart, method, nil)

    Map.merge(data, %{cart: cart, method: method})
  end

  defp delivery_checkout(conn, opts \\ []) do
    %{user: user} = data = delivery_cart(opts)
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

    Map.put(data, :conn, conn)
  end

  defp assert_delivery_untouched(cart, method) do
    assert is_nil(cart.shipping_country)
    assert cart.shipping_method_uuid == method.uuid
    assert Decimal.equal?(cart.shipping_amount, Decimal.new("5.00"))
  end

  defp account_checkout(conn, opts \\ []) do
    %{user: user} = data = account_cart(opts)
    conn = put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

    Map.put(data, :conn, conn)
  end

  defp product(opts) do
    physical? = Keyword.get(opts, :physical, false)

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Taxed Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => if(physical?, do: "physical", else: "digital"),
        "requires_shipping" => physical?,
        "weight_grams" => if(physical?, do: 500, else: 0),
        "taxable" => Keyword.get(opts, :taxable, true)
      })

    product
  end

  # A profile's country defaults to "EE" in the schema and a blank form value
  # keeps the default, so a profile without one is written around the changeset
  # - as older rows and admin edits leave it.
  defp profile(user, country: country) do
    {:ok, profile} =
      Billing.create_billing_profile(user.uuid, %{
        "type" => "individual",
        "first_name" => "Test",
        "last_name" => "Buyer",
        "email" => user.email,
        "country" => "FR"
      })

    set_profile_country(profile, country)
  end

  defp set_profile_country(profile, country) do
    {1, _} =
      from(p in PhoenixKitBilling.BillingProfile, where: p.uuid == ^profile.uuid)
      |> TestRepo.update_all(set: [country: country])

    reloaded = Billing.get_billing_profile(profile.uuid)
    assert reloaded.country == country
    reloaded
  end

  defp with_address(profile) do
    {1, _} =
      from(p in PhoenixKitBilling.BillingProfile, where: p.uuid == ^profile.uuid)
      |> TestRepo.update_all(
        set: [address_line1: "1 Test Street", city: "Testville", postal_code: "10001"]
      )

    Billing.get_billing_profile(profile.uuid)
  end

  defp set_cart_country(cart, country) do
    {1, _} =
      from(c in PhoenixKitEcommerce.Cart, where: c.uuid == ^cart.uuid)
      |> TestRepo.update_all(set: [shipping_country: country])
  end

  defp configure(settings) do
    if default = settings[:default],
      do: Settings.update_setting_with_module("shop_default_tax_country", default, "shop")

    if company = settings[:company],
      do: Settings.update_json_setting("company_info", %{"country" => company})
  end

  defp billing_less_option, do: payment_option(requires_billing_profile: false)

  # Core seeds a row per payment option code, some of them active: flip one
  # into an online option and leave it the only one.
  defp payment_option(requires_billing_profile: requires?) do
    FakeProviders.use_fake_for_test()

    for other <- Billing.list_active_payment_options(),
        do: {:ok, _} = Billing.update_payment_option(other, %{"active" => false})

    attrs = %{
      "active" => true,
      "requires_billing_profile" => requires?,
      "provider" => "stripe"
    }

    {:ok, option} =
      case Billing.get_payment_option_by_code("stripe") do
        nil ->
          Billing.create_payment_option(
            Map.merge(attrs, %{"name" => "stripe", "code" => "stripe", "type" => "online"})
          )

        option ->
          Billing.update_payment_option(option, attrs)
      end

    option
  end

  defp second_option do
    {:ok, option} =
      case Billing.get_payment_option_by_code("bank_transfer") do
        nil ->
          Billing.create_payment_option(%{
            "name" => "bank_transfer",
            "code" => "bank_transfer",
            "type" => "offline",
            "active" => true
          })

        option ->
          Billing.update_payment_option(option, %{"active" => true})
      end

    option
  end

  defp assert_total(view, cart, amount) do
    currency = Shop.currency_for_code(Shop.get_cart!(cart.uuid).currency)

    assert has_element?(
             view,
             "#checkout-summary-total",
             Helpers.format_price(Decimal.new(amount), currency)
           )
  end

  defp confirm_order(view) do
    view |> element(@confirm) |> render_click()
    assert_redirect(view)
  end

  defp placed_order(cart) do
    Billing.get_order_by_uuid(Shop.get_cart!(cart.uuid).metadata["order_uuid"])
  end
end
