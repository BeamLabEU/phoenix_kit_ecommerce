defmodule PhoenixKitEcommerce.GuestOrderAttach do
  @moduledoc """
  Gives an account the guest orders placed for its address before its holder
  proved that address.

  A guest order has no account until the buyer uses the link mailed to them
  (`PhoenixKitEcommerce.GuestAccountClaim`), and that link is short-lived and
  never sent again. When the holder of the address proves it later (a sign-in
  link, a social sign-in, a password reset, an email change),
  `GuestOrderAttach.Subscriber` hears core's `{:email_proven, …}` event and
  queues `Workers.GuestOrderAttachWorker`, which calls `run/2`.

  The proof is core's (`PhoenixKitEcommerce.CoreEmailProof`): it must be of
  the current address and exclusive, so a confirmed account that somebody else
  registered or confirmed by hand gets nothing. Only orders placed **before**
  the proof qualify; one that types the address afterwards waits for the next
  proof. On a core that records no proofs, this does nothing.

  Which orders qualify, and what attaching writes, is `GuestAccountClaim`'s:
  see `attach_earlier_order/2`. `shop_attach_guest_orders` switches it off
  (`PhoenixKitEcommerce.attach_guest_orders?/0`).
  """

  import Ecto.Query, warn: false

  require Logger

  alias PhoenixKit.Users.Auth
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.CoreEmailProof
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.Notifications

  # Orders attached in one run; the job comes back for the rest.
  @batch 100

  @doc """
  Attaches the account's earlier guest orders, oldest first, and tells the
  person how many arrived. `{:ok, count}`, with 0 for an account that gets
  nothing; `{:more, count}` when others are still waiting; `{:error,
  :attach_failed}` when some order raised or billing would not write it, so the
  job is tried again (the ones that went stay).

  `:limit` overrides the number of orders one run takes (#{@batch}, or
  `config :phoenix_kit_ecommerce, :guest_order_attach_batch`).
  """
  @spec run(String.t(), keyword()) ::
          {:ok | :more, non_neg_integer()} | {:error, :attach_failed}
  def run(user_uuid, opts \\ []) do
    with true <- Shop.enabled?() and Shop.attach_guest_orders?(),
         %{} = user <- Auth.get_user(user_uuid),
         true <- Auth.may_sign_in?(user),
         %DateTime{} = proven_at <- CoreEmailProof.proven_at(user) do
      attach_all(user, proven_at, Keyword.get_lazy(opts, :limit, &batch/0))
    else
      _ -> {:ok, 0}
    end
  end

  defp batch, do: Application.get_env(:phoenix_kit_ecommerce, :guest_order_attach_batch, @batch)

  defp attach_all(user, proven_at, limit) do
    {batch, rest} = user.email |> candidates(proven_at, limit + 1) |> Enum.split(limit)

    if rest != [] do
      Logger.warning("[Shop] account #{user.uuid}: more than #{limit} earlier guest orders")
    end

    results = Enum.map(batch, &attach_one(&1, user))
    attached = Enum.count(results, &(&1 == :ok))

    if attached > 0, do: Notifications.guest_orders_added(user, attached)

    cond do
      :error in results -> {:error, :attach_failed}
      # Only after progress: a batch that nothing could be taken from would
      # come back for ever.
      rest != [] and attached > 0 -> {:more, attached}
      true -> {:ok, attached}
    end
  end

  # A filter only: `attach_earlier_order/2` checks each order again under its
  # locks.
  defp candidates(email, proven_at, limit) do
    email = email |> String.trim() |> String.downcase()

    Billing.Order
    |> where([o], is_nil(o.user_uuid) and is_nil(o.trashed_at))
    |> where([o], o.inserted_at < ^DateTime.truncate(proven_at, :second))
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
    case GuestAccountClaim.attach_earlier_order(order_uuid, user.uuid) do
      {:error, reason} ->
        kind = if is_atom(reason), do: reason, else: :invalid

        Logger.warning("[Shop] order #{order_uuid}: not added to account #{user.uuid} (#{kind})")

        :error

      result ->
        result
    end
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
