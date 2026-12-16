defmodule PhoenixKitEcommerce.GuestAccountModeTest do
  @moduledoc """
  Whether a guest checkout gives the buyer an account (`shop_guest_account_mode`).

  `"always"` (the default) creates an unconfirmed account and sends the
  confirmation email, as guest checkout always did. `"opt_in"` creates one
  only when the buyer asks (`create_account: true`), and then sends one sign-in
  link that confirms the address and signs the buyer in; otherwise the order
  is placed with no account and no account email at all. Neither mode writes
  the typed name onto an account that already exists.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Users.MagicLink
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OrderEmailHandler
  alias PhoenixKitEcommerce.OrderEmails

  setup do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
    end)

    :ok
  end

  test "the mode is always by default, and an unknown value reads as always" do
    assert Shop.guest_account_mode() == :always

    Settings.update_setting_with_module("shop_guest_account_mode", "bogus", "shop")
    assert Shop.guest_account_mode() == :always

    opt_in!()
    assert Shop.guest_account_mode() == :opt_in
  end

  describe "always" do
    test "creates an account and sends the confirmation email" do
      email = unique_email()

      assert {:ok, order} = convert(email)

      assert %User{confirmed_at: nil} = Auth.get_user(order.user_uuid)
      assert [mail] = account_mails()
      assert mail.to == [{email, email}] or mail.to == [{"", email}]
      assert mail.text_body =~ "/users/confirm/"
    end

    test "a returning guest's order does not rename their account" do
      email = unique_email()
      {:ok, first} = convert(email, %{"first_name" => "Original", "last_name" => "Name"})
      flush_mails()

      {:ok, second} = convert(email, %{"first_name" => "Someone", "last_name" => "Else"})

      assert second.user_uuid == first.user_uuid
      assert %{first_name: "Original", last_name: "Name"} = Auth.get_user(first.user_uuid)
    end
  end

  describe "opt_in without asking for an account" do
    setup do
      opt_in!()
      :ok
    end

    test "places the order with no account and sends no account email" do
      email = unique_email()

      assert {:ok, order} = convert(email)

      assert is_nil(order.user_uuid)
      assert order.billing_snapshot["email"] == email
      assert order.metadata["guest_account"] == "none"
      assert is_nil(Auth.get_user_by_email(email))
      assert account_mails() == []
    end

    test "the order without an account is paid, and its emails reach the typed address" do
      email = unique_email()
      {:ok, order} = convert(email)
      assert is_nil(order.user_uuid)

      assert {:ok, confirmed} = PhoenixKitBilling.confirm_order(order)
      assert {:ok, paid} = PhoenixKitBilling.mark_order_paid(confirmed)
      assert paid.status == "paid"
      assert :ok = OrderEmailHandler.handle_order_event(:paid, paid)

      for kind <- ~w(buyer_placed buyer_paid) do
        assert :ok = OrderEmails.deliver(kind, PhoenixKitBilling.get_order(paid.uuid))
        assert [mail] = account_mails()
        assert Enum.any?(mail.to, fn {_name, address} -> address == email end)
        refute (mail.html_body || "") =~ "/dashboard/orders"
      end
    end

    test "leaves an existing confirmed account alone" do
      user = confirmed_user()

      assert {:ok, order} = convert(user.email, %{"first_name" => "Not", "last_name" => "Owner"})

      assert is_nil(order.user_uuid)
      assert PhoenixKitBilling.list_user_orders(user.uuid) == []
      assert Auth.get_user(user.uuid).first_name == user.first_name
      assert account_mails() == []
    end

    test "leaves a previous guest's account alone" do
      email = unique_email()
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      {:ok, first} = convert(email, %{"first_name" => "Original", "last_name" => "Name"})
      opt_in!()
      flush_mails()

      assert {:ok, order} = convert(email, %{"first_name" => "Someone", "last_name" => "Else"})

      assert is_nil(order.user_uuid)
      assert %{first_name: "Original"} = Auth.get_user(first.user_uuid)
      assert length(PhoenixKitBilling.list_user_orders(first.user_uuid)) == 1
      assert account_mails() == []
    end
  end

  describe "opt_in asking for an account" do
    setup do
      opt_in!()
      :ok
    end

    test "creates the account and sends one sign-in link that confirms it" do
      email = unique_email()

      assert {:ok, order} = convert(email, %{}, create_account: true)

      assert %User{confirmed_at: nil} = user = Auth.get_user(order.user_uuid)
      assert user.email == email
      assert order.metadata["guest_account"] == "login_link"

      assert [mail] = account_mails()
      refute mail.text_body =~ "/users/confirm/"
      assert mail.text_body =~ "return_to=" <> URI.encode_www_form("/dashboard/orders")

      assert {:ok, signed_in} = mail |> magic_token() |> MagicLink.verify_magic_link()
      assert signed_in.uuid == user.uuid
      refute is_nil(Auth.get_user(user.uuid).confirmed_at)
    end

    test "reuses the buyer's own guest account without renaming it" do
      email = unique_email()

      {:ok, first} =
        convert(email, %{"first_name" => "Original", "last_name" => "Name"}, create_account: true)

      flush_mails()

      {:ok, second} =
        convert(email, %{"first_name" => "Someone", "last_name" => "Else"}, create_account: true)

      assert second.user_uuid == first.user_uuid
      assert %{first_name: "Original"} = Auth.get_user(first.user_uuid)
      assert [_link] = account_mails()
    end

    test "does not duplicate or attach to a confirmed account, and sends it a sign-in link" do
      user = confirmed_user()

      assert {:ok, order} =
               convert(user.email, %{"first_name" => "Not", "last_name" => "Owner"},
                 create_account: true
               )

      assert is_nil(order.user_uuid)
      assert order.metadata["guest_account"] == "login_link"
      assert PhoenixKitBilling.list_user_orders(user.uuid) == []
      assert users_with_email(user.email) == 1
      assert Auth.get_user(user.uuid).first_name == user.first_name

      assert [mail] = account_mails()
      assert {:ok, signed_in} = mail |> magic_token() |> MagicLink.verify_magic_link()
      assert signed_in.uuid == user.uuid
    end

    test "does not attach to an unconfirmed account somebody registered" do
      email = unique_email()

      {:ok, squatter} =
        Auth.register_user(%{
          "email" => email,
          "password" => "squatter-password-123",
          "first_name" => "Squat"
        })

      assert {:ok, order} = convert(email, %{}, create_account: true)

      assert is_nil(order.user_uuid)
      assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []
      assert Auth.get_user(squatter.uuid).first_name == "Squat"
    end

    test "is not honoured while sign-in links are off" do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      email = unique_email()

      assert {:ok, order} = convert(email, %{}, create_account: true)

      assert is_nil(order.user_uuid)
      assert order.metadata["guest_account"] == "none"
      assert account_mails() == []
    end
  end

  test "create_account is ignored under always" do
    email = unique_email()

    assert {:ok, order} = convert(email, %{}, create_account: true)

    assert order.user_uuid
    assert [mail] = account_mails()
    assert mail.text_body =~ "/users/confirm/"
  end

  defp opt_in!,
    do: Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")

  defp convert(email, extra \\ %{}, opts \\ []) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Guest Mode Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.create_cart(session_id: "guest-mode-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    data = "EE" |> complete_billing("guest-mode") |> Map.merge(extra) |> Map.put("email", email)

    Shop.convert_cart_to_order(cart, [billing_data: data] ++ opts)
  end

  defp unique_email, do: "guest-mode-#{System.unique_integer([:positive])}@example.com"

  defp confirmed_user do
    {:ok, user} =
      Auth.register_user(%{
        "email" => unique_email(),
        "password" => "owner-password-123",
        "first_name" => "Real",
        "last_name" => "Owner"
      })

    user |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now(:second)) |> Repo.update!()
  end

  defp users_with_email(email),
    do: Repo.aggregate(from(u in User, where: u.email == ^email), :count)

  # What the conversion itself mailed: the order emails go through Oban jobs,
  # which never run on their own in tests.
  defp account_mails, do: collect([])

  defp flush_mails, do: collect([])

  defp collect(acc) do
    receive do
      {:email, mail} -> collect(acc ++ [mail])
    after
      0 -> acc
    end
  end

  defp magic_token(mail) do
    [_, token] = Regex.run(~r{/users/magic-link/([A-Za-z0-9_\-]+)}, mail.text_body)
    token
  end
end
