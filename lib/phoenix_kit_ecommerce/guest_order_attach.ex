defmodule PhoenixKitEcommerce.GuestOrderAttach do
  @moduledoc """
  Gives a proven account the guest orders placed earlier for its address.

  A guest order has no account until the buyer uses the link mailed to them
  (`PhoenixKitEcommerce.GuestAccountClaim`), and that link is short-lived and
  never sent again. A buyer who proves the address another way later gets the
  orders then: `GuestOrderAttach.Subscriber` hears core's session and
  confirmation events and queues `Workers.GuestOrderAttachWorker`, which
  calls `run/2`.

  Neither event proves anything by itself (a password sign-in of an
  unconfirmed account creates a session too), so `run/2` reads the account
  again and gives it something only when it is confirmed and may sign in.
  Which orders qualify, and what attaching writes, is `GuestAccountClaim`'s:
  see `attach_earlier_order/2`.

  `shop_attach_guest_orders` switches it off
  (`PhoenixKitEcommerce.attach_guest_orders?/0`, on by default).
  """

  import Ecto.Query, warn: false

  require Logger

  alias PhoenixKit.Users.Auth
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.Notifications

  # Orders attached in one run; an address with more gets the rest on its
  # next sign-in.
  @max_per_run 100

  @doc """
  Attaches the account's earlier guest orders, oldest first, and tells the
  person how many arrived. `{:ok, count}`, with 0 for an account that gets
  nothing; `{:error, :attach_failed}` when some order raised, so the job is
  tried again (the ones that went stay).

  `:limit` overrides the number of orders one run takes (#{@max_per_run}).
  """
  @spec run(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, :attach_failed}
  def run(user_uuid, opts \\ []) do
    with true <- Shop.enabled?() and Shop.attach_guest_orders?(),
         %{} = user <- Auth.get_user(user_uuid),
         true <- GuestAccountClaim.proven?(user) do
      attach_all(user, Keyword.get(opts, :limit, @max_per_run))
    else
      _ -> {:ok, 0}
    end
  end

  defp attach_all(user, limit) do
    {batch, rest} = user.email |> candidates(limit + 1) |> Enum.split(limit)

    if rest != [] do
      Logger.warning(
        "[Shop] account #{user.uuid}: more than #{limit} earlier guest orders; " <>
          "the rest are added at its next sign-in"
      )
    end

    results = Enum.map(batch, &attach_one(&1, user))
    attached = Enum.count(results, &(&1 == :ok))

    if attached > 0, do: Notifications.guest_orders_added(user, attached)

    if :error in results, do: {:error, :attach_failed}, else: {:ok, attached}
  end

  # A filter only: `attach_earlier_order/2` checks each order again under its
  # locks.
  defp candidates(email, limit) do
    email = email |> String.trim() |> String.downcase()

    Billing.Order
    |> where([o], is_nil(o.user_uuid) and is_nil(o.trashed_at))
    |> where([o], fragment("lower(btrim(?->>'email')) = ?", o.billing_snapshot, ^email))
    |> where([o], fragment("?->>'source' = 'shop_checkout'", o.metadata))
    |> where([o], fragment("?->>'guest_account' IN ('login_link', 'none')", o.metadata))
    |> where([o], fragment("?->>'guest_account_claimed_at' IS NULL", o.metadata))
    |> order_by([o], asc: o.inserted_at, asc: o.uuid)
    |> limit(^limit)
    |> select([o], o.uuid)
    |> repo().all()
  end

  # One order's failure does not keep the others from arriving. The exception's
  # message may quote the address: log its kind only.
  defp attach_one(order_uuid, user) do
    GuestAccountClaim.attach_earlier_order(order_uuid, user.uuid)
  rescue
    error ->
      Logger.error(
        "[Shop] order #{order_uuid}: not added to account #{user.uuid} " <>
          "(#{inspect(error.__struct__)})"
      )

      :error
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
