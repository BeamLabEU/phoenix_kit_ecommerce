defmodule PhoenixKitEcommerce.GuestOrderAttachTest do
  @moduledoc """
  A proven account gets the guest orders placed earlier for its address
  (`PhoenixKitEcommerce.GuestOrderAttach`): driven by core's own session and
  confirmation events, through the subscriber and the job.
  """

  use PhoenixKitEcommerce.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitEcommerce.Test.Repo

  import ExUnit.CaptureLog

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.GuestOrderAttach
  alias PhoenixKitEcommerce.GuestOrderAttach.Subscriber
  alias PhoenixKitEcommerce.SearchFixtures
  alias PhoenixKitEcommerce.Workers.GuestOrderAttachWorker

  @action "shop.guest_orders_added"

  setup do
    Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
    Settings.update_boolean_setting("magic_link_login_enabled", true)

    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
    end)

    :ok
  end

  describe "through core's events" do
    setup do
      pid = start_supervised!({Subscriber, name: :guest_order_attach_under_test})
      # The subscriptions are made after init; this waits for them.
      :sys.get_state(pid)
      %{subscriber: pid}
    end

    test "a sign-in of a confirmed account attaches the matching guest orders", ctx do
      email = unique_email()
      order = guest_order!(email)
      user = confirmed_user!(email)

      Auth.generate_user_session_token(user)
      run_queued!(ctx, user)

      assert owner(order) == user.uuid
    end

    test "confirming an account later attaches them, an old stub's included", ctx do
      email = unique_email()
      order = guest_order!(email)

      # A stub as an earlier release left it: no password of its own and no
      # order stamped with its address, so the claim link would refuse it.
      {:ok, stub} = Auth.create_guest_user(%{email: email})
      assert is_nil(stub.confirmed_at)

      {:ok, confirmed} = Auth.confirm_user_from_external_proof(stub)
      run_queued!(ctx, confirmed)

      assert owner(order) == confirmed.uuid
    end

    test "an unconfirmed account gets nothing, signed in or not", ctx do
      email = unique_email()
      order = guest_order!(email)
      user = unconfirmed_user!(email)

      Auth.generate_user_session_token(user)
      run_queued!(ctx, user)

      assert owner(order) == nil
      assert count_added_notifications() == 0
    end

    test "several events for one account queue one job", ctx do
      user = confirmed_user!(unique_email())

      Auth.generate_user_session_token(user)
      Auth.generate_user_session_token(user)
      :sys.get_state(ctx.subscriber)

      assert [_one] = queued(user)
    end

    test "queues nothing while the setting is off", ctx do
      Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")
      user = confirmed_user!(unique_email())

      Auth.generate_user_session_token(user)
      :sys.get_state(ctx.subscriber)

      assert queued(user) == []
    end

    test "queues nothing while the shop is off", ctx do
      user = confirmed_user!(unique_email())
      Settings.update_setting("shop_enabled", "false")

      Auth.generate_user_session_token(user)
      :sys.get_state(ctx.subscriber)

      assert queued(user) == []
    end

    test "ignores what it does not know", ctx do
      send(ctx.subscriber, {:user_updated, %User{}})
      send(ctx.subscriber, {:session_revoked, Ecto.UUID.generate()})
      send(ctx.subscriber, :noise)

      assert :sys.get_state(ctx.subscriber)
      assert Process.alive?(ctx.subscriber)
    end
  end

  describe "which orders" do
    test "the address is matched without case or surrounding spaces" do
      email = unique_email()
      order = guest_order!(email)
      set_snapshot_email!(order, "  " <> String.upcase(email) <> " ")
      user = confirmed_user!(email)

      assert :ok = perform(user)

      assert owner(order) == user.uuid
    end

    test "another address, another owner, and orders that were not an accountless guest's stay" do
      email = unique_email()
      user = confirmed_user!(email)
      other = confirmed_user!(unique_email())

      elsewhere = guest_order!(unique_email())
      owned = guest_order!(email)
      set_order!(owned, user_uuid: other.uuid)
      trashed = guest_order!(email)
      set_order!(trashed, trashed_at: DateTime.utc_now() |> DateTime.truncate(:second))
      # Orders that lost their owner (a deleted account): a signed-in buyer's
      # has no guest stamp, and a release that made a stub account for every
      # guest stamped "confirm" on the order it gave that stub.
      orphaned = guest_order!(email)
      drop_metadata!(orphaned, "guest_account")
      stubbed = guest_order!(email)
      put_metadata!(stubbed, "guest_account", "confirm")
      # One the shop's checkout did not place.
      foreign = guest_order!(email)
      put_metadata!(foreign, "source", "admin")
      # One already given to an account once, which has since been deleted.
      reclaimed = guest_order!(email)
      put_metadata!(reclaimed, "guest_account_claimed_at", "2026-01-01T00:00:00Z")

      assert :ok = perform(user)

      assert owner(elsewhere) == nil
      assert owner(owned) == other.uuid

      for order <- [trashed, orphaned, stubbed, foreign, reclaimed],
          do: assert(owner(order) == nil)

      assert count_added_notifications() == 0
    end

    test "a service, a managed and a deactivated account get nothing" do
      managed = [
        account_type: "organization",
        managed_by_members: true,
        organization_name: "Managed Co",
        first_name: nil,
        last_name: nil
      ]

      for change <- [[api_only: true], managed, [is_active: false]] do
        email = unique_email()
        order = guest_order!(email)
        user = email |> confirmed_user!() |> Ecto.Changeset.change(change) |> Repo.update!()

        assert :ok = perform(user)

        assert owner(order) == nil, "attached to #{inspect(change)}"
      end
    end

    test "an account that is gone is nothing to do" do
      assert :ok = perform_job(GuestOrderAttachWorker, %{"user_uuid" => Ecto.UUID.generate()})
    end
  end

  describe "what attaching writes" do
    test "bumps the revision, moves invoices and payments, drops a live link and is logged" do
      email = unique_email()
      order = guest_order!(email)
      put_metadata!(order, "guest_account_claim", %{"hash" => "x"})

      stored = PhoenixKitBilling.get_order(order.uuid)
      {:ok, invoice} = PhoenixKitBilling.create_invoice_from_order(stored)

      transaction =
        Repo.insert!(%PhoenixKitBilling.Transaction{
          transaction_number: "TXN-ATTACH-#{System.unique_integer([:positive])}",
          amount: Decimal.new("10.00"),
          currency: "EUR",
          payment_method: "bank",
          invoice_uuid: invoice.uuid
        })

      revision = PhoenixKitBilling.Order.revision(stored)
      user = confirmed_user!(email)

      assert :ok = perform(user)

      attached = PhoenixKitBilling.get_order(order.uuid)
      assert attached.user_uuid == user.uuid
      assert PhoenixKitBilling.Order.revision(attached) == revision + 1
      refute Map.has_key?(attached.metadata, "guest_account_claim")
      assert Repo.get!(PhoenixKitBilling.Invoice, invoice.uuid).user_uuid == user.uuid
      assert Repo.get!(PhoenixKitBilling.Transaction, transaction.uuid).user_uuid == user.uuid

      row = assert_activity_logged("shop.guest_order_attached", resource_uuid: order.uuid)
      refute inspect(row) =~ email
    end

    test "a second run changes nothing and tells nothing again" do
      email = unique_email()
      order = guest_order!(email)
      user = confirmed_user!(email)

      assert :ok = perform(user)
      revision = revision(order)
      assert :ok = perform(user)

      assert revision(order) == revision
      assert count_added_notifications() == 1
    end

    test "a run is capped: the rest waits for the next one, and it says so" do
      email = unique_email()
      orders = for _ <- 1..3, do: guest_order!(email)
      user = confirmed_user!(email)

      log = capture_log(fn -> assert {:ok, 2} = GuestOrderAttach.run(user.uuid, limit: 2) end)

      assert Enum.count(orders, &(owner(&1) == user.uuid)) == 2
      assert log =~ "more than 2"
      refute log =~ email

      assert {:ok, 1} = GuestOrderAttach.run(user.uuid, limit: 2)
      assert Enum.all?(orders, &(owner(&1) == user.uuid))
    end

    test "the setting switches it off, on by default" do
      assert Shop.attach_guest_orders?()

      email = unique_email()
      order = guest_order!(email)
      user = confirmed_user!(email)
      Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")

      refute Shop.attach_guest_orders?()
      assert :ok = perform(user)
      assert owner(order) == nil
    end
  end

  describe "telling the person" do
    test "one notification with the count, linking to their orders" do
      email = unique_email()
      for _ <- 1..2, do: guest_order!(email)
      user = confirmed_user!(email)

      assert :ok = perform(user)

      assert added_texts(user) == ["2 earlier orders were added to your account"]
      assert [link] = notification_links_mentioning("earlier orders")
      assert link =~ "/dashboard/orders"
    end

    test "in the recipient's language" do
      SearchFixtures.enable_languages!(["en", "ru"])

      email = unique_email()
      for _ <- 1..2, do: guest_order!(email)
      user = confirmed_user!(email)
      {:ok, user} = Auth.set_user_custom_field(user, "preferred_locale", "ru")

      assert :ok = perform(user)

      assert added_texts(user) == ["В ваш аккаунт добавлены 2 ранее оформленных заказа"]
      assert [link] = notification_links_mentioning("заказ")
      assert link =~ "/ru/dashboard/orders"
    end

    test "nothing is said when nothing was attached" do
      user = confirmed_user!(unique_email())

      assert :ok = perform(user)

      assert added_texts(user) == []
    end
  end

  # ── helpers ────────────────────────────────────────────────────────

  defp perform(user), do: perform_job(GuestOrderAttachWorker, %{"user_uuid" => user.uuid})

  defp queued(user),
    do: all_enqueued(worker: GuestOrderAttachWorker, args: %{"user_uuid" => user.uuid})

  # What core broadcast has reached the subscriber; run the job it queued.
  defp run_queued!(%{subscriber: subscriber}, user) do
    :sys.get_state(subscriber)
    assert [job] = queued(user)
    assert :ok = perform_job(GuestOrderAttachWorker, job.args)
  end

  defp unique_email, do: "attach-#{System.unique_integer([:positive])}@example.com"

  # A guest order with no account and no link, as the checkout places it.
  defp guest_order!(email) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Attach Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.create_cart(session_id: "attach-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)
    data = "EE" |> complete_billing("attach") |> Map.put("email", email)
    {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data)
    assert is_nil(order.user_uuid)
    order
  end

  # Somebody else is the site's first user (core confirms and makes that one
  # Owner).
  defp unconfirmed_user!(email) do
    fixture_user()
    email = fixture_user(%{"email" => email})
    email |> Ecto.Changeset.change(confirmed_at: nil) |> Repo.update!()
  end

  defp confirmed_user!(email) do
    %{"email" => email}
    |> fixture_user()
    |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now() |> DateTime.truncate(:second))
    |> Repo.update!()
  end

  defp owner(order), do: PhoenixKitBilling.get_order(order.uuid).user_uuid

  defp revision(order),
    do: order.uuid |> PhoenixKitBilling.get_order() |> PhoenixKitBilling.Order.revision()

  defp set_order!(order, fields) do
    from(o in PhoenixKitBilling.Order, where: o.uuid == ^order.uuid)
    |> Repo.update_all(set: fields)
  end

  defp set_snapshot_email!(order, email) do
    stored = PhoenixKitBilling.get_order(order.uuid)
    set_order!(order, billing_snapshot: Map.put(stored.billing_snapshot, "email", email))
  end

  defp put_metadata!(order, key, value) do
    stored = PhoenixKitBilling.get_order(order.uuid)
    set_order!(order, metadata: Map.put(stored.metadata, key, value))
  end

  defp drop_metadata!(order, key) do
    stored = PhoenixKitBilling.get_order(order.uuid)
    set_order!(order, metadata: Map.delete(stored.metadata, key))
  end

  defp count_added_notifications, do: length(added_rows())

  defp added_texts(user) do
    for %{recipient_uuid: recipient, metadata: metadata} <- added_rows(),
        Ecto.UUID.cast!(recipient) == user.uuid,
        do: metadata["notification_text"]
  end

  defp added_rows do
    "phoenix_kit_notifications"
    |> select([n], %{recipient_uuid: n.recipient_uuid, metadata: n.metadata})
    |> Repo.all()
    |> Enum.filter(&(&1.metadata["action"] == @action))
  end
end
