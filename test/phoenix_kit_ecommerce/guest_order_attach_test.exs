defmodule PhoenixKitEcommerce.GuestOrderAttachTest do
  @moduledoc """
  An account whose holder proves its email address gets the guest orders placed
  with it before (`PhoenixKitEcommerce.GuestOrderAttach`): driven by core's own
  proof events, through the subscriber and the job. Needs a core that records
  proofs; `GuestOrderAttachOlderCoreTest` covers one that does not.
  """

  use PhoenixKitEcommerce.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitEcommerce.Test.Repo

  import ExUnit.CaptureLog

  import PhoenixKitEcommerce.OrderFixtures, only: [invoiced_after_lock: 3, locks_taken: 1]

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Users.Auth.UserToken
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.GuestOrderAttach
  alias PhoenixKitEcommerce.GuestOrderAttach.Subscriber
  alias PhoenixKitEcommerce.Notifications
  alias PhoenixKitEcommerce.SearchFixtures
  alias PhoenixKitEcommerce.Workers.GuestOrderAttachWorker

  @moduletag :needs_email_proof

  # The proof functions are missing from an older core, where these tests are
  # excluded but still compiled.
  @compile {:no_warn_undefined, PhoenixKit.Users.Auth}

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
    setup :start_subscriber

    test "a first magic-link visit attaches the matching guest orders", ctx do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      run_queued!(ctx, user)

      assert owner(order) == user.uuid
    end

    test "a mailed password reset attaches them, what came before it does not", ctx do
      email = unique_email()
      order = guest_order!(email)
      user = registered_user!(email)

      {:ok, user} = Auth.admin_confirm_user(user)
      Auth.generate_user_session_token(user)
      :sys.get_state(ctx.subscriber)
      assert queued(user) == []

      reset_password!(user)
      run_queued!(ctx, user)

      assert owner(order) == user.uuid
    end

    test "the job carries the proof's time", ctx do
      user = proven_user!(unique_email())
      :sys.get_state(ctx.subscriber)

      assert [job] = queued(user)
      assert {:ok, at, 0} = DateTime.from_iso8601(job.args["proven_at"])
      assert at == proof_at(user)
    end

    test "several proofs for one account queue one job", ctx do
      user = proven_user!(unique_email())
      prove!(user)
      :sys.get_state(ctx.subscriber)

      assert [_one] = queued(user)
    end

    test "queues nothing while the setting is off", ctx do
      Settings.update_setting_with_module("shop_attach_guest_orders", "false", "shop")

      user = proven_user!(unique_email())
      :sys.get_state(ctx.subscriber)

      assert queued(user) == []
    end

    test "queues nothing while the shop is off", ctx do
      Settings.update_setting("shop_enabled", "false")

      user = proven_user!(unique_email())
      :sys.get_state(ctx.subscriber)

      assert queued(user) == []
    end

    test "ignores what it does not know", ctx do
      send(ctx.subscriber, {:user_updated, %User{}})
      send(ctx.subscriber, {:session_created, %User{uuid: Ecto.UUID.generate()}, %{}})
      send(ctx.subscriber, {:user_confirmed, %User{uuid: Ecto.UUID.generate()}})
      send(ctx.subscriber, :noise)

      assert :sys.get_state(ctx.subscriber)
      assert Process.alive?(ctx.subscriber)
      assert all_enqueued(worker: GuestOrderAttachWorker) == []
    end
  end

  # Ways to hold an account of an address without having proven it, or while
  # somebody else can still enter it.
  describe "an account that only looks like the address holder's" do
    setup :start_subscriber

    test "one somebody registered and an operator confirmed gets nothing", ctx do
      email = unique_email()
      order = guest_order!(email)
      stranger = registered_user!(email)

      {:ok, stranger} = Auth.admin_confirm_user(stranger)
      Auth.generate_user_session_token(stranger)
      :sys.get_state(ctx.subscriber)

      assert queued(stranger) == []
      assert :ok = perform(stranger)
      assert owner(order) == nil
      assert count_added_notifications() == 0
    end

    test "one confirmed by the mailed link, until a password reset", ctx do
      email = unique_email()
      order = guest_order!(email)
      user = registered_user!(email)

      # The address holder clicks the confirmation of an account a stranger made.
      {token, user_token} = UserToken.build_email_token(user, "confirm")
      Repo.insert!(user_token)
      {:ok, user} = Auth.confirm_user(token)
      assert :ok = perform(user)
      assert owner(order) == nil

      # Their own sign-in link proves the address, and the stranger's password stays.
      user = prove!(user)
      run_queued!(ctx, user)
      assert owner(order) == nil

      reset_password!(user)
      run_queued!(ctx, user)
      assert owner(order) == user.uuid
    end

    test "a proven account whose email an operator changed gets nothing", ctx do
      victim = unique_email()
      order = guest_order!(victim)
      user = proven_user!(unique_email())
      run_queued!(ctx, user)

      {:ok, user} = Auth.update_user_profile(user, %{"email" => victim})
      Auth.generate_user_session_token(user)

      assert :ok = perform(user)
      assert owner(order) == nil
      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
    end
  end

  # Core may announce a proof made inside a transaction before it commits.
  describe "a proof that is announced before it can be read" do
    setup do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)
      %{order: order, user: user}
    end

    test "the job waits for it", ctx do
      age_proof!(ctx.user, 7_200)

      assert {:snooze, seconds} = perform(ctx.user, DateTime.utc_now(:second))
      assert is_integer(seconds) and seconds > 0
      assert owner(ctx.order) == nil

      prove!(ctx.user)

      assert :ok = perform(ctx.user, proof_at(ctx.user))
      assert owner(ctx.order) == ctx.user.uuid
    end

    test "but not for ever: it then goes by the proof it can read", ctx do
      age_proof!(ctx.user, 1_800)

      assert :ok = perform(ctx.user, DateTime.add(DateTime.utc_now(:second), -120))
      assert owner(ctx.order) == ctx.user.uuid
    end

    test "a proof dropped since is not waited for after a while either", ctx do
      {:ok, user} = Auth.update_user_profile(ctx.user, %{"email" => unique_email()})

      assert :ok = perform(user, DateTime.add(DateTime.utc_now(:second), -120))
      assert owner(ctx.order) == nil
    end
  end

  describe "only orders placed before the proof" do
    test "a later one waits for the next proof" do
      email = unique_email()
      user = proven_user!(email)
      age_proof!(user, 7_200)
      # Placed an hour ago: after the two-hour-old proof.
      order = guest_order!(email)

      assert :ok = perform(user)
      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == nil

      prove!(user)

      assert :ok = perform(user)
      assert owner(order) == user.uuid
    end

    test "one placed in the proof's own second waits too" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)
      set_order!(order, inserted_at: proof_at(user))

      assert :ok = perform(user)
      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == nil

      set_order!(order, inserted_at: DateTime.add(proof_at(user), -1))

      assert :ok = perform(user)
      assert owner(order) == user.uuid
    end
  end

  # A claim link proves the inbox, not who else can enter an existing account.
  describe "the claim link and a confirmed account" do
    test "a proven account gets the order, and the use of the link is recorded" do
      email = unique_email()
      {order, token} = linked_order!(email)
      user = proven_user!(email)

      assert {:ok, %{uuid: uuid}, _order} = GuestAccountClaim.redeem(order.uuid, token)
      assert uuid == user.uuid
      assert owner(order) == user.uuid

      assert %{method: "external_proof", exclusive: true} =
               Auth.email_proof(Auth.get_user(user.uuid))
    end

    test "one somebody else may enter is left alone until a password reset" do
      email = unique_email()
      {order, token} = linked_order!(email)
      {:ok, user} = Auth.admin_confirm_user(registered_user!(email))

      assert {:error, :reset_required} = GuestAccountClaim.redeem(order.uuid, token)
      assert owner(order) == nil
      assert Auth.email_proof(Auth.get_user(user.uuid)) == nil
      # The link is not spent: it works once the reset has ended the other ways in.
      assert {:ok, _} = GuestAccountClaim.peek(order.uuid, token)

      reset_password!(user)

      assert {:ok, %{uuid: uuid}, _order} = GuestAccountClaim.redeem(order.uuid, token)
      assert uuid == user.uuid
      assert owner(order) == user.uuid
    end
  end

  describe "which orders" do
    test "the address is matched without case or surrounding spaces" do
      email = unique_email()
      order = guest_order!(email)
      set_snapshot_email!(order, "  " <> String.upcase(email) <> " ")
      user = proven_user!(email)

      assert :ok = perform(user)

      assert owner(order) == user.uuid
    end

    test "another address, another owner, and orders that were not an accountless guest's stay" do
      email = unique_email()
      user = proven_user!(email)
      other = proven_user!(unique_email())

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
        user = email |> proven_user!() |> Ecto.Changeset.change(change) |> Repo.update!()

        assert :ok = perform(user)

        assert owner(order) == nil, "attached to #{inspect(change)}"
      end
    end

    test "an account that is gone is nothing to do" do
      assert :ok = perform_job(GuestOrderAttachWorker, %{"user_uuid" => Ecto.UUID.generate()})
    end
  end

  # `attach_earlier_order/2` is called on a candidate list that may be stale by
  # the time the order's locks are held.
  describe "the check under the order's locks" do
    test "an order that has an owner by now stays with them" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)
      other = proven_user!(unique_email())
      set_order!(order, user_uuid: other.uuid)

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == other.uuid
      refute_activity_logged("shop.guest_order_attached", resource_uuid: order.uuid)
    end

    test "an account without a proof by now gets nothing" do
      email = unique_email()
      order = guest_order!(email)
      {:ok, user} = Auth.admin_confirm_user(registered_user!(email))

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == nil
    end

    test "a proven account that is deactivated by now gets nothing" do
      email = unique_email()
      order = guest_order!(email)
      user = email |> proven_user!() |> Ecto.Changeset.change(is_active: false) |> Repo.update!()

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == nil
    end

    test "an account of another address gets nothing" do
      order = guest_order!(unique_email())
      user = proven_user!(unique_email())

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert owner(order) == nil
    end

    test "a link redeemed first: nothing left to attach" do
      email = unique_email()
      {order, token} = linked_order!(email)

      assert {:ok, user, _order} = GuestAccountClaim.redeem(order.uuid, token)
      revision = revision(order)

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert revision(order) == revision
      assert {:ok, _order} = GuestAccountClaim.attached_order(order.uuid, token)
      assert :error = GuestAccountClaim.attached_order(order.uuid, "another-token")

      assert_activity_logged("shop.guest_account_claimed",
        resource_uuid: order.uuid,
        actor_uuid: user.uuid
      )
    end

    test "attached first: the link does nothing more, and is still recognised" do
      email = unique_email()
      {order, token} = linked_order!(email)
      user = proven_user!(email)

      assert :ok = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      revision = revision(order)

      assert {:error, :invalid} = GuestAccountClaim.redeem(order.uuid, token)
      assert revision(order) == revision
      assert {:ok, %{uuid: uuid}} = GuestAccountClaim.attached_order(order.uuid, token)
      assert uuid == order.uuid
      assert :error = GuestAccountClaim.attached_order(order.uuid, "another-token")
    end
  end

  describe "billing writes the order" do
    test "billing busy: the job fails, to be tried again, and the order stays" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      Application.put_env(:phoenix_kit_ecommerce, :billing_assign_user, fn _, _, _ ->
        {:error, :invoices_busy}
      end)

      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :billing_assign_user) end)

      assert {:error, :attach_failed} = perform(user)
      assert is_nil(owner(order))
      assert count_added_notifications() == 0

      Application.delete_env(:phoenix_kit_ecommerce, :billing_assign_user)

      assert :ok = perform(user)
      assert owner(order) == user.uuid
      assert count_added_notifications() == 1
    end

    test "billing will not give orders to that account: the order is left" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      Application.put_env(:phoenix_kit_ecommerce, :billing_assign_user, fn _, _, _ ->
        {:error, :user_not_assignable}
      end)

      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :billing_assign_user) end)

      assert :skipped = GuestAccountClaim.attach_earlier_order(order.uuid, user.uuid)
      assert :ok = perform(user)
      assert is_nil(owner(order))
      assert count_added_notifications() == 0
    end

    test "the job locks the order's invoices before the order" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      locks = locks_taken(fn -> assert :ok = perform(user) end)

      assert owner(order) == user.uuid
      assert [:invoices, :order | _] = locks
    end

    test "an invoice made while the order was locked: the job starts over" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      Application.put_env(:phoenix_kit_ecommerce, :billing_assign_user, false)
      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :billing_assign_user) end)

      {result, locked} = invoiced_after_lock(order, 3, fn -> perform(user) end)

      assert result == {:error, :attach_failed}
      assert locked == 3
      assert is_nil(owner(order))

      {result, locked} = invoiced_after_lock(order, 1, fn -> perform(user) end)

      assert result == :ok
      assert locked == 2
      assert owner(order) == user.uuid
    end

    @tag :needs_billing_assign
    test "through billing's function, which logs it with no actor" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)
      revision = revision(order)

      assert :ok = perform(user)

      assert owner(order) == user.uuid
      assert revision(order) == revision + 1
      row = assert_activity_logged("billing.order_user_assigned", resource_uuid: order.uuid)
      assert is_nil(row.actor_uuid)
      assert_activity_logged("shop.guest_order_attached", resource_uuid: order.uuid)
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
      user = proven_user!(email)

      assert :ok = perform(user)

      attached = PhoenixKitBilling.get_order(order.uuid)
      assert attached.user_uuid == user.uuid
      assert PhoenixKitBilling.Order.revision(attached) == revision + 1
      refute Map.has_key?(attached.metadata, "guest_account_claim")
      assert Repo.get!(PhoenixKitBilling.Invoice, invoice.uuid).user_uuid == user.uuid
      assert Repo.get!(PhoenixKitBilling.Transaction, transaction.uuid).user_uuid == user.uuid

      # A job did it, not the person: no actor. And no target either, which
      # core would turn into a second notification, one per order.
      row =
        assert_activity_logged("shop.guest_order_attached",
          resource_uuid: order.uuid,
          metadata_has: %{"trigger" => "email_proof", "user_uuid" => user.uuid}
        )

      assert is_nil(row.actor_uuid)
      assert activity_targets("shop.guest_order_attached") == [nil]
      assert length(notification_rows(user)) == 1
      refute inspect(row) =~ email
    end

    test "a second run changes nothing and tells nothing again" do
      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)

      assert :ok = perform(user)
      revision = revision(order)
      assert :ok = perform(user)

      assert revision(order) == revision
      assert count_added_notifications() == 1
    end

    test "a run is capped: the rest waits for the next one, and it says so" do
      email = unique_email()
      orders = for _ <- 1..3, do: guest_order!(email)
      user = proven_user!(email)

      log = capture_log(fn -> assert {:more, 2} = GuestOrderAttach.run(user.uuid, limit: 2) end)

      assert Enum.count(orders, &(owner(&1) == user.uuid)) == 2
      assert log =~ "more than 2"
      refute log =~ email

      assert {:ok, 1} = GuestOrderAttach.run(user.uuid, limit: 2)
      assert Enum.all?(orders, &(owner(&1) == user.uuid))
    end

    # Later orders do not qualify, so they must not take up the batch.
    test "orders placed after the proof do not count against the batch" do
      email = unique_email()
      user = proven_user!(email)
      age_proof!(user, 1_800)
      earlier = guest_order!(email)
      set_order!(earlier, inserted_at: DateTime.add(DateTime.utc_now(:second), -3_600))
      later = for _ <- 1..3, do: guest_order!(email)

      for order <- later, do: set_order!(order, inserted_at: DateTime.utc_now(:second))

      log = capture_log(fn -> assert {:ok, 1} = GuestOrderAttach.run(user.uuid, limit: 2) end)

      refute log =~ "more than 2"
      assert owner(earlier) == user.uuid
      for order <- later, do: assert(owner(order) == nil)
    end

    test "the job comes back while more are waiting" do
      previous = Application.fetch_env(:phoenix_kit_ecommerce, :guest_order_attach_batch)
      Application.put_env(:phoenix_kit_ecommerce, :guest_order_attach_batch, 2)

      on_exit(fn ->
        case previous do
          {:ok, value} ->
            Application.put_env(:phoenix_kit_ecommerce, :guest_order_attach_batch, value)

          :error ->
            Application.delete_env(:phoenix_kit_ecommerce, :guest_order_attach_batch)
        end
      end)

      email = unique_email()
      orders = for _ <- 1..3, do: guest_order!(email)
      user = proven_user!(email)

      assert {:snooze, seconds} = perform(user)
      assert is_integer(seconds) and seconds > 0
      assert :ok = perform(user)
      assert Enum.all?(orders, &(owner(&1) == user.uuid))
    end

    test "on unless the shop switches it off" do
      assert Shop.attach_guest_orders?()

      email = unique_email()
      order = guest_order!(email)
      user = proven_user!(email)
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
      user = proven_user!(email)

      assert :ok = perform(user)

      assert added_texts(user) == ["2 earlier orders were added to your account"]
      assert [link] = notification_links_mentioning("earlier orders")
      assert link =~ "/dashboard/orders"
    end

    test "in the recipient's language" do
      SearchFixtures.enable_languages!(["en", "ru"])

      email = unique_email()
      for _ <- 1..2, do: guest_order!(email)
      user = proven_user!(email)
      {:ok, user} = Auth.set_user_custom_field(user, "preferred_locale", "ru")

      assert :ok = perform(user)

      assert added_texts(user) == ["В ваш аккаунт добавлены 2 ранее оформленных заказа"]
      assert [link] = notification_links_mentioning("заказ")
      assert link =~ "/ru/dashboard/orders"
    end

    test "takes the right Russian form for 1, 5 and 21" do
      SearchFixtures.enable_languages!(["en", "ru"])
      user = proven_user!(unique_email())
      {:ok, user} = Auth.set_user_custom_field(user, "preferred_locale", "ru")

      for count <- [1, 5, 21], do: Notifications.guest_orders_added(user, count)

      assert Enum.sort(added_texts(user)) ==
               Enum.sort([
                 "В ваш аккаунт добавлен 1 ранее оформленный заказ",
                 "В ваш аккаунт добавлено 5 ранее оформленных заказов",
                 "В ваш аккаунт добавлен 21 ранее оформленный заказ"
               ])
    end

    test "nothing is said when nothing was attached" do
      user = proven_user!(unique_email())

      assert :ok = perform(user)

      assert added_texts(user) == []
    end
  end

  # ── helpers ────────────────────────────────────────────────────────

  defp start_subscriber(_context) do
    pid = start_supervised!({Subscriber, name: :guest_order_attach_under_test})
    # The subscription is made after init; this waits for it.
    :sys.get_state(pid)
    %{subscriber: pid}
  end

  defp perform(user), do: perform_job(GuestOrderAttachWorker, %{"user_uuid" => user.uuid})

  defp perform(user, proven_at) do
    perform_job(GuestOrderAttachWorker, %{
      "user_uuid" => user.uuid,
      "proven_at" => DateTime.to_iso8601(proven_at)
    })
  end

  defp queued(user),
    do: all_enqueued(worker: GuestOrderAttachWorker, args: %{"user_uuid" => user.uuid})

  # What core broadcast has reached the subscriber; run the job it queued.
  defp run_queued!(%{subscriber: subscriber}, user) do
    :sys.get_state(subscriber)
    assert [job] = queued(user)
    assert :ok = perform_job(GuestOrderAttachWorker, job.args)
  end

  defp unique_email, do: "attach-#{System.unique_integer([:positive])}@example.com"

  # A guest order with no account and no link, as the checkout places it, an
  # hour ago: proof times and order times are cut to the second.
  defp guest_order!(email, opts \\ []) do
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
    {:ok, order} = Shop.convert_cart_to_order(cart, [billing_data: data] ++ opts)
    assert is_nil(order.user_uuid)
    set_order!(order, inserted_at: DateTime.add(DateTime.utc_now(:second), -3600))
    order
  end

  # A guest order whose buyer asked for the link, and the link's token.
  defp linked_order!(email) do
    order = guest_order!(email, create_account: true)
    assert_received {:email, mail}
    [_, token] = Regex.run(~r|/checkout/account/#{order.uuid}/([A-Za-z0-9_\-]+)|, mail.text_body)
    {order, token}
  end

  # An account whose holder has proven the address, made as core's magic link
  # makes it on a first visit. The site's first user, whom core makes Owner, is
  # somebody else.
  defp proven_user!(email) do
    fixture_user()
    {:ok, stub} = Auth.create_guest_user(%{email: email})
    prove!(stub)
  end

  # A new proof of the address, by the call core's sign-in link makes.
  defp prove!(user) do
    {:ok, user} =
      Auth.confirm_user_from_external_proof(user, method: "magic_link")

    Auth.get_user(user.uuid)
  end

  # Somebody registered the address with a password of their own.
  defp registered_user!(email) do
    fixture_user()
    fixture_user(%{"email" => email})
  end

  defp reset_password!(user) do
    {:ok, _user} =
      Auth.reset_user_password(Auth.get_user(user.uuid), %{password: "reset-password-12345"},
        proves_address: true
      )
  end

  defp proof_at(user), do: Auth.email_proof(Auth.get_user(user.uuid)).at

  # Only the time of a real proof is moved back.
  defp age_proof!(user, seconds) do
    at = DateTime.utc_now(:second) |> DateTime.add(-seconds) |> DateTime.to_iso8601()

    Repo.query!(
      "UPDATE phoenix_kit_users SET email_proof = " <>
        "jsonb_set(email_proof, '{at}', to_jsonb($2::text)) WHERE uuid = $1",
      [Ecto.UUID.dump!(user.uuid), at]
    )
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

  defp activity_targets(action) do
    "phoenix_kit_activities"
    |> where([a], a.action == ^action)
    |> select([a], a.target_uuid)
    |> Repo.all()
  end

  defp notification_rows(user) do
    "phoenix_kit_notifications"
    |> select([n], n.recipient_uuid)
    |> Repo.all()
    |> Enum.filter(&(Ecto.UUID.cast!(&1) == user.uuid))
  end

  defp added_rows do
    "phoenix_kit_notifications"
    |> select([n], %{recipient_uuid: n.recipient_uuid, metadata: n.metadata})
    |> Repo.all()
    |> Enum.filter(&(&1.metadata["action"] == @action))
  end
end
