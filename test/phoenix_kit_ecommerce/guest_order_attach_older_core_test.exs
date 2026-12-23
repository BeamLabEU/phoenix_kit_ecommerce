defmodule PhoenixKitEcommerce.GuestOrderAttachOlderCoreTest do
  @moduledoc """
  A core that records no proof of an email address: earlier guest orders are
  never attached, and the claim link behaves as before. The config makes any
  core read as such a one, so this runs on every build.
  """

  use PhoenixKitEcommerce.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitEcommerce.Test.Repo

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.CoreEmailProof
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.GuestOrderAttach
  alias PhoenixKitEcommerce.GuestOrderAttach.Subscriber
  alias PhoenixKitEcommerce.Workers.GuestOrderAttachWorker

  setup do
    Application.put_env(:phoenix_kit_ecommerce, :core_email_proof, false)
    Settings.update_setting_with_module("shop_attach_guest_orders", "true", "shop")
    Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
    Settings.update_boolean_setting("magic_link_login_enabled", true)

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_ecommerce, :core_email_proof)
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
    end)

    :ok
  end

  test "attaching is off, whatever is stored" do
    refute CoreEmailProof.available?()
    refute Shop.attach_guest_orders?()
    email = unique_email()
    order = guest_order!(email)
    user = confirmed_user!(email)

    assert {:ok, 0} = GuestOrderAttach.run(user.uuid)
    assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
    assert is_nil(PhoenixKitBilling.get_order(order.uuid).user_uuid)
  end

  test "the subscriber queues nothing" do
    pid = start_supervised!({Subscriber, name: :guest_order_attach_older_core})
    :sys.get_state(pid)
    user = confirmed_user!(unique_email())

    send(pid, {:email_proven, user, %{method: "magic_link", at: DateTime.utc_now()}})
    :sys.get_state(pid)

    assert all_enqueued(worker: GuestOrderAttachWorker) == []
  end

  test "the claim link still gives a confirmed account its order" do
    email = unique_email()
    order = guest_order!(email, create_account: true)
    assert_received {:email, mail}
    [_, token] = Regex.run(~r|/checkout/account/#{order.uuid}/([A-Za-z0-9_\-]+)|, mail.text_body)
    user = confirmed_user!(email)

    assert {:ok, %{uuid: uuid}, _order} = GuestAccountClaim.redeem(order.uuid, token)
    assert uuid == user.uuid
    assert PhoenixKitBilling.get_order(order.uuid).user_uuid == user.uuid
  end

  # ── helpers ────────────────────────────────────────────────────────

  defp unique_email, do: "older-#{System.unique_integer([:positive])}@example.com"

  # The site's first user, whom core makes Owner, is somebody else.
  defp confirmed_user!(email) do
    fixture_user()

    %{"email" => email}
    |> fixture_user()
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now(:second))
    |> Repo.update!()
    |> then(&Auth.get_user(&1.uuid))
  end

  defp guest_order!(email, opts \\ []) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Older Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.create_cart(session_id: "older-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    data = "EE" |> complete_billing("older") |> Map.put("email", email)
    {:ok, order} = Shop.convert_cart_to_order(cart, [billing_data: data] ++ opts)
    order
  end
end
