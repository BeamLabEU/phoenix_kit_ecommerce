defmodule PhoenixKitEcommerce.GuestCheckoutAccountReuseTest do
  @moduledoc """
  A guest checkout types an email; that proves nothing about who owns an
  account already holding it. Checkout therefore never touches an account: the
  order is placed with no user, whatever holds the address, and only the link
  mailed to it (`GuestAccountClaim`) decides.

  An unconfirmed account somebody registered has a password its creator knows,
  so confirming it or binding the order to it would show the shopper's name and
  address to whoever signed up with that address first. Only an unconfirmed
  account an earlier release's guest checkout made (a random password, its
  `custom_fields["source"]` stamp, and an order of its own under the same
  address) is confirmed by the link.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  import Ecto.Query

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.Test.Repo, as: TestRepo

  defp lang do
    PhoenixKitEcommerce.SlugResolver.normalize_language_public(
      PhoenixKitEcommerce.Translations.default_language()
    )
  end

  defp guest_cart do
    n = System.unique_integer([:positive])
    {:ok, cart} = Shop.create_cart(session_id: "s-#{System.unique_integer([:positive])}")

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Wand #{n}", lang() => "Wand #{n}"},
        "slug" => %{lang() => "guest-reuse-#{n}"},
        "price" => Decimal.new("21.80"),
        "status" => "active",
        "currency" => "USD",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    cart
  end

  # Registered with a password by someone else and never confirmed. The first
  # user of the sandbox is confirmed by core on registration, so a throwaway
  # goes first and the confirmation is cleared in any case.
  defp register_unconfirmed!(attrs) do
    {:ok, _first} =
      Auth.register_user(%{
        "email" => "first-#{System.unique_integer([:positive])}@example.com",
        "password" => "first-user-pass-123"
      })

    {:ok, user} = Auth.register_user(attrs)
    user |> Ecto.Changeset.change(confirmed_at: nil) |> TestRepo.update!()
  end

  defp billing(email), do: Map.put(complete_billing("US"), "email", email)

  defp unique_email, do: "victim-#{System.unique_integer([:positive])}@example.com"

  # The clear token exists only in the mail the conversion sent.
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

  # What an earlier release's guest checkout left: the account and an order of
  # its own under its address, marked as guest checkout.
  defp legacy_stub!(email) do
    {:ok, stub} = Auth.create_guest_user(%{email: email, first_name: "Old", last_name: "Guest"})
    assert stub.custom_fields["source"] == "guest_checkout"

    {:ok, order} = Shop.convert_cart_to_order(guest_cart(), billing_data: billing(email))

    metadata =
      Map.merge(order.metadata, %{
        "guest_checkout" => true,
        "guest_checkout_email" => String.downcase(email)
      })

    from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid)
    |> TestRepo.update_all(set: [user_uuid: stub.uuid, metadata: metadata])

    {Auth.get_user(stub.uuid), PhoenixKitBilling.get_order(order.uuid)}
  end

  defp users_with_email(email),
    do: TestRepo.aggregate(from(u in User, where: u.email == ^email), :count)

  # Core's profile form takes only the custom fields that are defined and
  # user-editable, so it no longer writes the stamp; any other write to the
  # account's `custom_fields` can, and the check must not trust it.
  defp forge_stamp(user) do
    {:ok, forged} =
      Auth.update_user_custom_fields(
        user,
        Map.put(user.custom_fields || %{}, "source", "guest_checkout"),
        ensure_definitions: false
      )

    assert forged.custom_fields["source"] == "guest_checkout"
    assert is_nil(forged.confirmed_at)
    forged
  end

  test "an unconfirmed REGISTERED account with the typed email is not touched by the order" do
    email = unique_email()

    squatter =
      register_unconfirmed!(%{
        "email" => email,
        "password" => "squatter-password-123",
        "first_name" => "Squat",
        "last_name" => "Ter"
      })

    assert is_nil(squatter.confirmed_at)
    cart = guest_cart()

    assert {:ok, order} =
             Shop.convert_cart_to_order(cart, billing_data: billing(email))

    assert is_nil(order.user_uuid)
    assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []

    # The shopper's name is not written onto the squatter's row, and it stays
    # unconfirmed even once the link is used.
    assert %{first_name: "Squat", last_name: "Ter"} = Auth.get_user(squatter.uuid)
    assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
    assert is_nil(Auth.get_user(squatter.uuid).confirmed_at)
    assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []
    assert TestRepo.get!(Cart, cart.uuid).status == "converted"
  end

  test "an account an earlier release made is not reused by the next order, only by its link" do
    email = unique_email()
    {stub, first} = legacy_stub!(email)
    assert first.user_uuid == stub.uuid
    assert Shop.guest_checkout_account?(stub)

    assert {:ok, second} = Shop.convert_cart_to_order(guest_cart(), billing_data: billing(email))
    assert is_nil(second.user_uuid)
    assert is_nil(Auth.get_user(stub.uuid).confirmed_at)

    assert {:ok, user, _order} = GuestAccountClaim.redeem(second.uuid, claim_token!(second))
    assert user.uuid == stub.uuid
    refute is_nil(Auth.get_user(stub.uuid).confirmed_at)
    assert length(PhoenixKitBilling.list_user_orders(stub.uuid)) == 2
  end

  test "a returning guest's stub is recognised whatever the letter case they type" do
    email = unique_email()
    {stub, _first} = legacy_stub!(email)

    assert {:ok, second} =
             Shop.convert_cart_to_order(guest_cart(), billing_data: billing(String.upcase(email)))

    assert {:ok, user, _order} = GuestAccountClaim.redeem(second.uuid, claim_token!(second))
    assert user.uuid == stub.uuid
  end

  test "a registered account that forged the guest stamp is not confirmed" do
    email = unique_email()

    squatter =
      register_unconfirmed!(%{"email" => email, "password" => "squatter-password-123"})

    squatter = forge_stamp(squatter)
    refute Shop.guest_checkout_account?(squatter)

    assert {:ok, order} = Shop.convert_cart_to_order(guest_cart(), billing_data: billing(email))

    assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
    assert is_nil(Auth.get_user(squatter.uuid).confirmed_at)
    assert PhoenixKitBilling.list_user_orders(squatter.uuid) == []
  end

  test "an order the forger placed while signed in is not proof either" do
    email = unique_email()

    squatter =
      register_unconfirmed!(%{"email" => email, "password" => "squatter-password-123"})

    squatter = forge_stamp(squatter)

    # Signed in with a guest cart: the logged-in branch, which marks nothing.
    assert {:ok, own} =
             Shop.convert_cart_to_order(guest_cart(),
               user_uuid: squatter.uuid,
               billing_data: billing(email)
             )

    assert own.user_uuid == squatter.uuid
    refute Map.has_key?(own.metadata, "guest_checkout")
    refute Map.has_key?(own.metadata, "guest_checkout_email")
    refute Shop.guest_checkout_account?(Auth.get_user(squatter.uuid))

    assert {:ok, order} = Shop.convert_cart_to_order(guest_cart(), billing_data: billing(email))
    assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
    assert is_nil(Auth.get_user(squatter.uuid).confirmed_at)
  end

  test "a real guest account whose email was changed to someone else's is not confirmed" do
    own_email = unique_email()
    victim_email = unique_email()
    {guest, _first} = legacy_stub!(own_email)

    {:ok, moved} = Auth.update_user_profile(guest, %{"email" => victim_email})
    assert moved.email == victim_email
    assert is_nil(moved.confirmed_at)
    refute Shop.guest_checkout_account?(Auth.get_user(moved.uuid))

    assert {:ok, order} =
             Shop.convert_cart_to_order(guest_cart(), billing_data: billing(victim_email))

    assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
    assert is_nil(Auth.get_user(moved.uuid).confirmed_at)
    assert length(PhoenixKitBilling.list_user_orders(moved.uuid)) == 1
  end

  test "a guest account with no marked order is not confirmed either" do
    email = unique_email()

    {:ok, guest} = Auth.create_guest_user(%{email: email, first_name: "Old", last_name: "Guest"})
    assert guest.custom_fields["source"] == "guest_checkout"
    refute Shop.guest_checkout_account?(guest)

    assert {:ok, order} = Shop.convert_cart_to_order(guest_cart(), billing_data: billing(email))

    assert {:error, :unavailable} = GuestAccountClaim.redeem(order.uuid, claim_token!(order))
    assert is_nil(Auth.get_user(guest.uuid).confirmed_at)
    assert users_with_email(email) == 1
  end
end
