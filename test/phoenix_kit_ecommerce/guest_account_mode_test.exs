defmodule PhoenixKitEcommerce.GuestAccountModeTest do
  @moduledoc """
  Whether a guest checkout gives the buyer an account (`shop_guest_account_mode`).

  `"always"` (the default) creates an unconfirmed account and sends the
  confirmation email, as guest checkout always did. `"opt_in"` places the order
  with no account; when the buyer asks (`create_account: true`) one link goes to
  the typed address, and only using it (`GuestAccountClaim`) makes the account
  and attaches the order. Neither mode writes
  the typed name onto an account that already exists.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Users.MagicLink
  alias PhoenixKit.Users.RateLimiter
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.OrderEmailHandler
  alias PhoenixKitEcommerce.OrderEmails

  setup do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      Settings.update_boolean_setting("allow_registration", true)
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

  test "guest_account_outcome/3 is the one decision" do
    assert Shop.guest_account_outcome(:always, false, false) == "confirm"
    assert Shop.guest_account_outcome(:always, true, true) == "confirm"
    assert Shop.guest_account_outcome(:opt_in, true, true) == "login_link"
    assert Shop.guest_account_outcome(:opt_in, true, false) == "none"
    assert Shop.guest_account_outcome(:opt_in, false, true) == "none"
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

    test "refuses an address that is no address" do
      for email <- bad_addresses() ++ ["a@b.c\n"] do
        assert {:error, %Ecto.Changeset{valid?: false}} = convert(email),
               "#{inspect(String.slice(email, 0, 30))}"
      end

      assert account_mails() == []

      assert [] =
               Repo.all(
                 from(o in PhoenixKitBilling.Order,
                   where: fragment("?->>'email' = ?", o.billing_snapshot, "not an email")
                 )
               )
    end

    test "refuses a missing address" do
      assert {:error, %Ecto.Changeset{valid?: false}} = convert("   ")
    end

    test "takes an address with plain spaces around it" do
      email = unique_email()
      assert {:ok, order} = convert("  " <> email <> " ")
      assert is_nil(order.user_uuid)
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

    test "places the order with no account, and mails one link that makes nothing" do
      email = unique_email()

      assert {:ok, order} = convert(email, %{}, create_account: true)

      assert is_nil(order.user_uuid)
      assert order.metadata["guest_account"] == "login_link"
      assert order.metadata["guest_account_mail"] == "sent"
      assert users_with_email(email) == 0

      assert [mail] = account_mails()
      refute mail.text_body =~ "/users/confirm/"
      assert {uuid, _token} = link(mail)
      assert uuid == order.uuid

      # Only a hash and an expiry are kept on the order.
      stored = PhoenixKitBilling.get_order(order.uuid).metadata
      assert %{"hash" => hash, "expires_at" => _} = stored["guest_account_claim"]
      {_uuid, token} = link(mail)
      refute inspect(stored) =~ token
      assert byte_size(hash) == 64
    end

    test "no account is offered while the site takes no new accounts" do
      assert Shop.guest_account_choice?()
      Settings.update_boolean_setting("allow_registration", false)
      refute Shop.guest_account_choice?()
    end

    test "a link used after registration closed makes no account" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      token = claim_token!(order)

      Settings.update_boolean_setting("allow_registration", false)

      assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, token)
      assert users_with_email(email) == 0
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    end

    test "looking at the link changes nothing" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      before = PhoenixKitBilling.get_order(order.uuid)

      assert {:ok, _order} = GuestAccountClaim.peek(order.uuid, claim_token!(order))

      assert PhoenixKitBilling.get_order(order.uuid).metadata == before.metadata
      assert users_with_email(email) == 0
    end

    test "using the link makes a confirmed account and attaches the order, once" do
      email = unique_email()

      {:ok, order} =
        convert(email, %{"first_name" => "Buyer", "last_name" => "Own"}, create_account: true)

      token = claim_token!(order)

      assert {:ok, user, attached} = GuestAccountClaim.redeem(order.uuid, token)

      assert user.email == email
      assert user.first_name == "Buyer"
      refute is_nil(Auth.get_user(user.uuid).confirmed_at)
      assert attached.user_uuid == user.uuid
      assert users_with_email(email) == 1

      stored = PhoenixKitBilling.get_order(order.uuid)
      assert stored.user_uuid == user.uuid
      refute Map.has_key?(stored.metadata, "guest_account_claim")
      assert [%{uuid: uuid}] = PhoenixKitBilling.list_user_orders(user.uuid)
      assert uuid == order.uuid

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
      assert users_with_email(email) == 1
    end

    test "using the link attaches the order to the buyer's confirmed account, without renaming it" do
      user = confirmed_user()

      {:ok, order} =
        convert(user.email, %{"first_name" => "Not", "last_name" => "Owner"},
          create_account: true
        )

      assert is_nil(order.user_uuid)
      assert PhoenixKitBilling.list_user_orders(user.uuid) == []

      assert {:ok, found, _order} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))

      assert found.uuid == user.uuid
      assert users_with_email(user.email) == 1
      assert Auth.get_user(user.uuid).first_name == user.first_name
      assert [_] = PhoenixKitBilling.list_user_orders(user.uuid)
    end

    test "an unconfirmed account somebody registered is never confirmed, signed in or given the order" do
      email = unique_email()
      squatter = unconfirmed_registered_user(email)
      password_hash = Auth.get_user(squatter.uuid).hashed_password
      flush_mails()

      assert {:ok, order} = convert(email, %{}, create_account: true)

      # The link goes to every address alike: it confirms nothing by itself.
      assert order.metadata["guest_account_mail"] == "sent"
      assert [mail] = account_mails()
      assert is_nil(order.user_uuid)
      {_uuid, token} = link(mail)

      assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, token)

      reloaded = Auth.get_user(squatter.uuid)
      assert is_nil(reloaded.confirmed_at)
      assert reloaded.hashed_password == password_hash
      assert reloaded.first_name == "Squat"
      assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
      assert users_with_email(email) == 1
    end

    test "an address registered between the order and the link is decided at the link" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      token = claim_token!(order)

      squatter = unconfirmed_registered_user(email)

      assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, token)
      assert is_nil(Auth.get_user(squatter.uuid).confirmed_at)
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)

      # Spent: the refusal does not leave a link to try again.
      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
    end

    test "a confirmed account is never signed into by another buyer's order" do
      user = confirmed_user()
      other = unique_email()
      {:ok, order} = convert(other, %{}, create_account: true)

      assert {:ok, made, _} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))

      assert made.email == other
      refute made.uuid == user.uuid
      assert PhoenixKitBilling.list_user_orders(user.uuid) == []
    end

    test "an account guest checkout itself made is confirmed by the link, and its own orders stay" do
      email = unique_email()
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      {:ok, first} = convert(email)
      stub = Auth.get_user(first.user_uuid)
      assert is_nil(stub.confirmed_at)

      opt_in!()
      flush_mails()
      {:ok, order} = convert(email, %{}, create_account: true)
      assert is_nil(order.user_uuid)

      assert {:ok, user, _order} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))

      assert user.uuid == stub.uuid
      refute is_nil(Auth.get_user(stub.uuid).confirmed_at)
      assert length(PhoenixKitBilling.list_user_orders(stub.uuid)) == 2
    end

    test "an order whose email was corrected after the link went cannot be claimed with it" do
      typo = unique_email()
      {:ok, order} = convert(typo, %{}, create_account: true)
      token = claim_token!(order)
      owner = confirmed_user()

      # The normal fix for a typo: an admin edits the order's email.
      stored = PhoenixKitBilling.get_order(order.uuid)
      snapshot = Map.put(stored.billing_snapshot, "email", owner.email)

      from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid)
      |> Repo.update_all(set: [billing_snapshot: snapshot])

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
      assert {:error, :invalid} = GuestAccountClaim.peek(order.uuid, token)
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
      assert PhoenixKitBilling.list_user_orders(owner.uuid) == []
      assert users_with_email(typo) == 0
    end

    test "two orders for one new address, used one after the other, share the account" do
      email = unique_email()
      {:ok, one} = convert(email, %{}, create_account: true)
      {:ok, two} = convert(email, %{}, create_account: true)

      assert {:ok, first, _} = GuestAccountClaim.redeem(one.uuid, claim_token!(one))
      assert {:ok, second, _} = GuestAccountClaim.redeem(two.uuid, claim_token!(two))

      assert first.uuid == second.uuid
      assert users_with_email(email) == 1
      assert length(PhoenixKitBilling.list_user_orders(first.uuid)) == 2
    end

    test "using the link bumps the revision, moves the invoices' payments and is logged" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      token = claim_token!(order)

      stored = PhoenixKitBilling.get_order(order.uuid)
      {:ok, invoice} = PhoenixKitBilling.create_invoice_from_order(stored)
      assert is_nil(invoice.user_uuid)

      transaction =
        Repo.insert!(%PhoenixKitBilling.Transaction{
          transaction_number: "TXN-CLAIM-#{System.unique_integer([:positive])}",
          amount: Decimal.new("10.00"),
          currency: "EUR",
          payment_method: "bank",
          invoice_uuid: invoice.uuid
        })

      revision = PhoenixKitBilling.Order.revision(stored)

      assert {:ok, user, _order} = GuestAccountClaim.redeem(order.uuid, token)

      after_claim = PhoenixKitBilling.get_order(order.uuid)
      assert after_claim.user_uuid == user.uuid
      assert PhoenixKitBilling.Order.revision(after_claim) == revision + 1
      assert Repo.get!(PhoenixKitBilling.Invoice, invoice.uuid).user_uuid == user.uuid
      assert Repo.get!(PhoenixKitBilling.Transaction, transaction.uuid).user_uuid == user.uuid

      row =
        assert_activity_logged("shop.guest_account_claimed",
          resource_uuid: order.uuid,
          metadata_has: %{"account_created" => true}
        )

      refute inspect(row) =~ email
    end

    test "a stub made from a mixed-case address is still ours to confirm, and its password is rotated" do
      email = unique_email()
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      {:ok, first} = convert(email)
      stub = Auth.get_user(first.user_uuid)

      from(u in User, where: u.uuid == ^stub.uuid)
      |> Repo.update_all(set: [email: String.upcase(email)])

      opt_in!()
      {:ok, order} = convert(email, %{}, create_account: true)

      assert {:ok, user, _order} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))

      assert user.uuid == stub.uuid
      refute is_nil(Auth.get_user(stub.uuid).confirmed_at)
      refute Auth.get_user(stub.uuid).hashed_password == stub.hashed_password
    end

    test "the link lives as long as core's sign-in link, which the mail says" do
      assert GuestAccountClaim.lifetime_minutes() == MagicLink.expiry_minutes()
    end

    test "the email is stored without the spaces it was typed with" do
      email = unique_email()

      assert {:ok, order} = convert("  " <> email <> " ", %{}, create_account: true)

      assert PhoenixKitBilling.get_order(order.uuid).billing_snapshot["email"] == email
    end

    test "a service account is not given the order" do
      user = confirmed_user()
      user |> Ecto.Changeset.change(api_only: true) |> Repo.update!()

      {:ok, order} = convert(user.email, %{}, create_account: true)

      assert order.metadata["guest_account_mail"] == "sent"
      assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
      assert PhoenixKitBilling.list_user_orders(user.uuid) == []
    end

    test "a deactivated account is not given the order" do
      user = confirmed_user()
      user |> Ecto.Changeset.change(is_active: false) |> Repo.update!()

      {:ok, order} = convert(user.email, %{}, create_account: true)

      assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    end

    test "a company's order, with no person's name on it, still gets its account" do
      email = unique_email()

      company = %{
        "type" => "company",
        "company_name" => "Example Company",
        "first_name" => "",
        "last_name" => ""
      }

      {:ok, order} = convert(email, company, create_account: true)
      refute Map.has_key?(order.billing_snapshot, "first_name")

      assert {:ok, user, _order} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
      assert user.email == email
      refute is_nil(user.confirmed_at)
      assert PhoenixKitBilling.get_order(order.uuid).user_uuid == user.uuid
    end

    test "a wrong, foreign or expired link is refused and makes nothing" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      {:ok, other} = convert(unique_email(), %{}, create_account: true)
      token = claim_token!(order)

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token <> "x")
      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, claim_token!(other))
      assert {:error, :invalid} = GuestAccountClaim.redeem("not-a-uuid", token)
      assert {:error, :invalid} = GuestAccountClaim.peek(order.uuid, "")
      assert users_with_email(email) == 0

      expire!(order)
      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
      assert {:error, :invalid} = GuestAccountClaim.peek(order.uuid, token)
      assert users_with_email(email) == 0
    end

    test "a link is no good once sign-in links are switched off" do
      {:ok, order} = convert(unique_email(), %{}, create_account: true)
      token = claim_token!(order)
      Settings.update_boolean_setting("magic_link_login_enabled", false)

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
      assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
    end

    test "an order that already has an account cannot be claimed again" do
      email = unique_email()
      {:ok, order} = convert(email, %{}, create_account: true)
      token = claim_token!(order)
      owner = confirmed_user()

      from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid)
      |> Repo.update_all(set: [user_uuid: owner.uuid])

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
    end

    test "refuses an address that is no address" do
      for email <- bad_addresses() do
        assert {:error, %Ecto.Changeset{valid?: false}} =
                 convert(email, %{}, create_account: true),
               "#{inspect(String.slice(email, 0, 30))}"
      end

      assert account_mails() == []
    end

    test "records that the link went" do
      assert {:ok, order} = convert(unique_email(), %{}, create_account: true)
      assert order.metadata["guest_account_mail"] == "sent"
      assert PhoenixKitBilling.get_order(order.uuid).metadata["guest_account_mail"] == "sent"
    end

    test "records a link core's limit refused, keeps no token, and logs it with the order number" do
      email = unique_email()
      exhaust_link_limit!(email)

      log =
        capture_log(fn ->
          assert {:ok, order} = convert(email, %{}, create_account: true)
          send(self(), {:order, order})
        end)

      assert_received {:order, order}
      assert order.metadata["guest_account_mail"] == "refused"
      stored = PhoenixKitBilling.get_order(order.uuid).metadata
      assert stored["guest_account_mail"] == "refused"
      refute Map.has_key?(stored, "guest_account_claim")
      assert account_mails() == []
      assert log =~ order.order_number
    end

    test "asks core's limit with the buyer's IP address" do
      ip = "203.0.113.7"

      Enum.find_value(1..50, fn _ ->
        match?(
          {:error, :rate_limit_exceeded},
          RateLimiter.check_magic_link_rate_limit(unique_email(), ip)
        )
      end) || flunk("core's per-IP limit was never reached")

      assert {:ok, order} = convert(unique_email(), %{}, create_account: true, ip_address: ip)
      assert order.metadata["guest_account_mail"] == "refused"

      assert {:ok, other} = convert(unique_email(), %{}, create_account: true)
      assert other.metadata["guest_account_mail"] == "sent"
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

  describe "always, as before" do
    test "the confirmation email is within core's limit for confirmation emails" do
      email = unique_email()

      Enum.find_value(1..50, fn _ ->
        match?(
          {:error, :rate_limit_exceeded},
          RateLimiter.check_confirmation_resend_rate_limit(email)
        )
      end) || flunk("core's per-address limit was never reached")

      log =
        capture_log(fn ->
          assert {:ok, order} = convert(email)
          send(self(), {:order, order})
        end)

      assert_received {:order, order}
      assert order.user_uuid
      assert account_mails() == []
      assert order.metadata["guest_account_mail"] == "refused"
      assert log =~ "not sent: rate limit exceeded"
      refute log =~ ~r/\[Shop\][^\n]*#{Regex.escape(email)}/
    end

    test "an account guest checkout made is reused; a registered one is refused" do
      email = unique_email()
      {:ok, first} = convert(email)
      assert is_nil(Auth.get_user(first.user_uuid).confirmed_at)

      # Account and order are attached BEFORE the address is proven: the
      # confirmation email is the proof, afterwards. That is the mode's contract.
      assert {:ok, second} = convert(email, %{"first_name" => "Someone"})
      assert second.user_uuid == first.user_uuid

      registered = confirmed_user()

      assert {:error, :email_already_registered} = convert(registered.email)

      squatter = unconfirmed_registered_user(unique_email())
      assert {:error, :email_already_registered} = convert(squatter.email)
      assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []
    end
  end

  test "create_account is ignored under always" do
    email = unique_email()

    assert {:ok, order} = convert(email, %{}, create_account: true)

    assert order.user_uuid
    assert [mail] = account_mails()
    assert mail.text_body =~ "/users/confirm/"
  end

  defp bad_addresses do
    ["not an email", "a@b.c\r\nBcc: x@y.z", String.duplicate("a", 5000) <> "@example.com"]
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

  # Registered with a password by someone else and never confirmed. The first
  # user of the sandbox is confirmed by core on registration, so a throwaway
  # goes first and the confirmation is cleared in any case.
  defp unconfirmed_registered_user(email) do
    {:ok, _first} =
      Auth.register_user(%{"email" => unique_email(), "password" => "first-user-pass-123"})

    {:ok, user} =
      Auth.register_user(%{
        "email" => email,
        "password" => "squatter-password-123",
        "first_name" => "Squat"
      })

    user |> Ecto.Changeset.change(confirmed_at: nil) |> Repo.update!()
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

  defp exhaust_link_limit!(email) do
    Enum.find_value(1..50, fn _ ->
      match?({:error, :rate_limit_exceeded}, RateLimiter.check_magic_link_rate_limit(email))
    end) || flunk("core's per-address limit was never reached")
  end

  # The order and token a link in the mail carries.
  defp link(mail) do
    [_, uuid, token] =
      Regex.run(~r|/checkout/account/([0-9a-f\-]{36})/([A-Za-z0-9_\-]+)|, mail.text_body)

    {uuid, token}
  end

  # The clear token exists only in the mail. Read without taking the mail
  # out of the mailbox.
  defp claim_token!(order) do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.find_value(messages, fn
      {:email, mail} ->
        case Regex.run(~r{/checkout/account/#{order.uuid}/([A-Za-z0-9_\-]+)}, mail.text_body) do
          [_, token] -> token
          nil -> nil
        end

      _other ->
        nil
    end) || flunk("no link was mailed for order #{order.uuid}")
  end

  defp expire!(order) do
    current = PhoenixKitBilling.get_order(order.uuid)
    claim = Map.put(current.metadata["guest_account_claim"], "expires_at", "2020-01-01T00:00:00Z")

    from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid)
    |> Repo.update_all(set: [metadata: Map.put(current.metadata, "guest_account_claim", claim)])
  end
end
