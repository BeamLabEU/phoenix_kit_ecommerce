defmodule PhoenixKitEcommerce.GuestAccountClaim do
  @moduledoc """
  The account of a guest checkout, made only once the buyer has shown they own
  the address. Every guest is sent the link under `shop_guest_account_mode:
  "always"`; under `"opt_in"` only a guest who ticked "Create an account".

  Nothing is made or attached at checkout. The order is placed with no user,
  and one email goes to the typed address with a link that carries a secret
  only that inbox holds. Using it is the proof, and only then (`redeem/2`):

  - no account holds the address: one is made, confirmed, and the order is
    attached to it;
  - a confirmed account holds it: the order is attached to that account, but
    only when the account's own proof of the address is exclusive
    (`CoreEmailProof`); otherwise somebody else may be able to enter it, so
    nothing is changed, the link stays live, and the buyer is asked to reset
    the password first (`{:error, :reset_required}`);
  - an unconfirmed account that checkout itself made (a random password
    nobody knows; an earlier release made one for every guest under `always`)
    holds it: it is confirmed, and the order is attached;
  - anything else, an unconfirmed account somebody *registered* (its creator
    knows the password), a service account: nothing is confirmed, attached or
    signed in, and the order stays without an account.

  The decision is taken at redemption, not when the link is sent, because
  somebody can register the address in between. The link is sent to every
  address alike, whatever holds it, so neither the page nor the mail's
  existence says anything about the address.

  The order is attached to the account that holds *the order's own email*,
  never to whoever happens to be signed in in that browser. The link is also
  bound to the address it was mailed to (`"email_hash"`): if an admin
  corrects the order's email afterwards, the old link stops working instead
  of signing its holder in as whoever holds the new address.

  ## The token

  32 random bytes, kept on the order as a SHA-256 hash with an expiry
  (`metadata["guest_account_claim"]`), never stored in the clear. It is
  single-use: the order row is locked, the hash checked, and the key removed in
  the same transaction that attaches the order. The link opens a page that
  changes nothing (mail scanners follow links); a form on it posts the
  redemption.

  The link lives `lifetime_minutes/0`, core's sign-in link lifetime
  (`MagicLink.expiry_minutes/0`), because the mail is core's sign-in-link
  email and says how long that lives.

  ## What using it writes

  In one transaction, taking the locks in billing's order (the order's
  invoices by uuid, then the order): an advisory lock per address (two orders
  for one new address redeemed together would otherwise race on the insert),
  the order's `user_uuid`, its revision (`user_uuid` is a revision field, so a
  synced system is told the buyer changed), the `user_uuid` of the invoices'
  transactions recorded before it, and the invoices' own. Billing's
  `assign_order_user/3` writes them where billing has it; an older billing has
  no way to move a confirmed or paid order to a user, and there the shop does it
  with locked `update_all`s. `shop.guest_account_claimed` goes to the activity
  log after the commit.

  ## Without the link

  When the holder of an account later proves its address,
  `PhoenixKitEcommerce.GuestOrderAttach` gives it the orders placed before the
  proof, one `attach_earlier_order/2` at a time, with the same locks and the
  same writes (logged as `shop.guest_order_attached`). The link then does
  nothing, and its page says the order is already in the account
  (`attached_order/2`), as it does after the link itself was used.
  """

  import Ecto.Query, warn: false

  require Logger

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Users.MagicLink
  alias PhoenixKit.Users.RateLimiter
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce.Activity
  alias PhoenixKitEcommerce.CoreEmailProof

  @key "guest_account_claim"
  # The hashes of a link whose order was attached without it.
  @used_key "guest_account_claim_used"

  @doc "How long a link lives, in minutes: core's sign-in link lifetime."
  @spec lifetime_minutes() :: pos_integer()
  def lifetime_minutes, do: MagicLink.expiry_minutes()

  @doc "The path of the page a link opens (not locale-prefixed)."
  @spec path(String.t(), String.t()) :: String.t()
  def path(order_uuid, token),
    do: Routes.path("/checkout/account/#{order_uuid}/#{token}", locale: :none)

  @doc """
  Makes the link for `order` and emails it to `email` (the order's typed
  address). `"sent"` or `"refused"` (a limit, or the mail server); never
  raises. After the checkout commit, so a failure here fails nothing.

  Core's limits per address, IP address (`opts[:ip_address]`) and site-wide
  for sign-in links apply. A link asked without an IP address skips the
  per-IP one; that is logged once per node.
  """
  @spec send_link(struct(), String.t(), keyword()) :: String.t()
  def send_link(order, email, opts) do
    warn_without_ip(opts[:ip_address])

    with :ok <- RateLimiter.check_magic_link_rate_limit(email, opts[:ip_address]),
         {:ok, token} <- issue(order, email) do
      case deliver(order, email, token, opts[:language]) do
        :ok ->
          "sent"

        :error ->
          forget(order)
          "refused"
      end
    else
      {:error, reason} ->
        Logger.warning(
          "[Shop] order #{order.order_number}: guest account link not sent: #{inspect(reason)}"
        )

        "refused"
    end
  rescue
    error ->
      log_link_failed(order, inspect(error.__struct__), __STACKTRACE__)
      "refused"
  catch
    kind, _value ->
      log_link_failed(order, to_string(kind), __STACKTRACE__)
      "refused"
  end

  @doc """
  Whether `token` is a live link for the order, and nothing else: no write.
  `{:ok, order}` or `{:error, :invalid}`.
  """
  @spec peek(String.t(), String.t()) :: {:ok, struct()} | {:error, :invalid}
  def peek(order_uuid, token) do
    with {:ok, uuid} <- cast_uuid(order_uuid),
         true <- is_binary(token),
         %{} = order <- repo().get(Billing.Order, uuid),
         true <- live?(order, token) do
      {:ok, order}
    else
      _ -> {:error, :invalid}
    end
  end

  @doc """
  Whether the site takes new accounts: core's `allow_registration` setting
  (default on). Reads as closed when the setting cannot be read.
  """
  @spec registration_open?() :: boolean()
  def registration_open? do
    PhoenixKit.Settings.get_boolean_setting("allow_registration", true)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # Retries, and the wait between them, when billing finds the order's invoices
  # in use (`:invoices_busy`).
  @busy_retries 2
  @busy_wait_ms 100

  # How long a second reset of one account waits for the first, how often it
  # looks, and how long the first may keep the connection the lock lives on.
  @reset_lock_wait_ms 10_000
  @reset_lock_poll_ms 100
  @reset_checkout_timeout 60_000

  @doc """
  Uses the link: decides the account (see the moduledoc), attaches the order
  to it and consumes the token, in one transaction.

  - `{:ok, user, order}`: the buyer proved the address; `user` holds the
    order now.
  - `{:error, :unavailable}`: the link was good, but the address belongs to an
    account that must not be confirmed or given this order, or has no account
    while the site takes no new ones (`registration_open?/0`). The link is
    spent; the order stays without an account.
  - `{:error, :reset_required}`: the link was good, but the confirmed account
    of the address has no exclusive proof. Nothing is written and the link
    stays live, so it works after a password reset.
  - `{:error, :invalid}`: unknown, used or expired link, or passwordless
    sign-in is off.
  - `{:error, :busy}`: an invoice was being made or paid for the order just
    now. Nothing was written and the link stays live, so try again.

  Should billing refuse the order for any other reason, the answer is
  `:unavailable` with the link kept.
  """
  @spec redeem(String.t(), String.t()) ::
          {:ok, struct(), struct()}
          | {:error, :invalid | :unavailable | :reset_required | :busy}
  def redeem(order_uuid, token) do
    with true <- PhoenixKitWeb.Users.Auth.magic_link_login_enabled?(),
         {:ok, uuid} <- cast_uuid(order_uuid),
         true <- is_binary(token) do
      redeemed(transaction_retrying(fn -> redeem_locked(uuid, token) end), uuid)
    else
      _ -> {:error, :invalid}
    end
  end

  # The transaction's outcome as `redeem/2` answers it; an error outside `:ok`
  # is one it was rolled back with.
  defp redeemed({:ok, {:ok, user, order, created?}}, _uuid) do
    log_claimed(order, user, created?)
    {:ok, user, order}
  end

  defp redeemed({:ok, {:error, _reason} = error}, _uuid), do: error
  defp redeemed({:error, :invoices_busy}, _uuid), do: {:error, :busy}

  defp redeemed({:error, reason}, uuid) do
    Logger.warning("[Shop] order #{uuid}: billing refused it (#{refusal(reason)})")
    {:error, :unavailable}
  end

  @doc """
  `redeem/2` for a buyer who asked to reset everything: when the confirmed
  account of the address is one the claim would refuse, every way into it is
  ended first (`CoreEmailProof.reset/1`), then the link is used. The account is
  reset before the order's transaction, so core can count what is left.

  `{:error, :blocked}`: something would keep the reset from proving the account
  (`reset_offer/1` says what), and nothing was changed.
  `{:error, :reset_not_enough}`: the account **was** reset and the order still
  did not go to it, so no second reset is to be offered.
  A link that is not good resets nothing.

  One reset runs at a time for an address. A second one waits for it, then
  looks at the link and the account again; `{:error, :busy}` if the wait is
  too long.
  """
  @spec reset_and_redeem(String.t(), String.t()) ::
          {:ok, struct(), struct()}
          | {:error,
             :invalid
             | :unavailable
             | :reset_required
             | :blocked
             | :reset_not_enough
             | :busy}
  def reset_and_redeem(order_uuid, token) do
    with true <- PhoenixKitWeb.Users.Auth.magic_link_login_enabled?(),
         {:ok, order} <- peek(order_uuid, token) do
      with_reset_lock(order_email(order), fn -> reset_then_redeem(order_uuid, token) end)
    else
      false -> {:error, :invalid}
      {:error, _reason} = error -> error
    end
  end

  # The link and the account are looked at under the lock: the reset this one
  # waited for may have used the one and proven the other.
  defp reset_then_redeem(order_uuid, token) do
    with {:ok, order} <- peek(order_uuid, token) do
      case reset_account(order) do
        :untouched -> redeem(order_uuid, token)
        :reset -> redeem_after_reset(order_uuid, token)
        {:error, _reason} = error -> error
      end
    end
  end

  # One reset at a time per address: a double submit would otherwise end every
  # way in twice, the second taking the session the first had just made. The
  # lock is the connection's and not a transaction's, because core counts what
  # is left of an account only once its reset has committed. Polled, so that a
  # waiter holds no connection while it sleeps (billing locks the start of a
  # payment the same way).
  defp with_reset_lock(email, fun) do
    wait =
      Application.get_env(:phoenix_kit_ecommerce, :reset_lock_wait_ms, @reset_lock_wait_ms)

    reset_lock_loop(
      "guest_account_reset:" <> email,
      System.monotonic_time(:millisecond) + wait,
      fun
    )
  end

  defp reset_lock_loop(key, deadline, fun) do
    attempt =
      repo().checkout(fn -> try_reset_lock(key, fun) end, timeout: @reset_checkout_timeout)

    case attempt do
      {:ran, result} ->
        result

      :held ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@reset_lock_poll_ms)
          reset_lock_loop(key, deadline, fun)
        else
          {:error, :busy}
        end
    end
  end

  defp try_reset_lock(key, fun) do
    case repo().query!("SELECT pg_try_advisory_lock(hashtext($1))", [key]) do
      %{rows: [[true]]} ->
        try do
          {:ran, fun.()}
        after
          release_reset_lock(key)
        end

      _held ->
        :held
    end
  end

  # `false`: this connection does not hold the lock. Behind a transaction-mode
  # pooler the two statements can reach different server connections, and the
  # lock then stays on the other one. The key holds the address: not logged.
  defp release_reset_lock(key) do
    case repo().query!("SELECT pg_advisory_unlock(hashtext($1))", [key]) do
      %{rows: [[true]]} ->
        :ok

      _not_held ->
        Logger.warning(
          "[Shop] the guest account reset lock was not released: resets for that address " <>
            "answer busy while another database connection holds it (a transaction-mode pooler?)"
        )
    end
  end

  # Core can reset and still not call the account proven (a module that cannot
  # say what it holds, a credential added meanwhile). Everything is gone by
  # now, so whatever stops the claim is answered as that.
  defp redeem_after_reset(order_uuid, token) do
    case redeem(order_uuid, token) do
      {:ok, _user, _order} = claimed -> claimed
      # The account is proven and the link kept: the card asks to try again.
      {:error, :busy} = busy -> busy
      {:error, _reason} -> {:error, :reset_not_enough}
    end
  end

  @doc """
  What the buyer may be offered for the account of the order's address:
  `:offer` (end every way in and add the order), `{:blocked, blockers}` (that
  would not prove the account, so it is not offered), or `:none` (no account
  that needs it). Changes nothing.
  """
  @spec reset_offer(struct()) :: :offer | {:blocked, [atom()]} | :none
  def reset_offer(order) do
    user = Auth.get_user_by_email(order_email(order))

    if resettable?(user) do
      case CoreEmailProof.reset_blockers(user) do
        [] -> :offer
        blockers -> {:blocked, blockers}
      end
    else
      :none
    end
  end

  # Only an account the claim would answer `:reset_required` for; any other is
  # left to `redeem/2`.
  defp reset_account(order) do
    user = Auth.get_user_by_email(order_email(order))

    if resettable?(user), do: reset(user, order), else: :untouched
  end

  defp resettable?(%User{confirmed_at: confirmed_at} = user) when not is_nil(confirmed_at) do
    Auth.may_sign_in?(user) and not CoreEmailProof.exclusive?(user)
  end

  defp resettable?(_user), do: false

  # Core logs what it removed only when there was more than a password.
  defp reset(user, order) do
    case CoreEmailProof.reset(user) do
      {:ok, reset_user} ->
        Activity.log("shop.guest_account_reset",
          mode: "auto",
          actor_uuid: user.uuid,
          resource_type: "user",
          resource_uuid: user.uuid,
          target_uuid: user.uuid,
          metadata: %{"order_uuid" => order.uuid}
        )

        if CoreEmailProof.proven?(reset_user),
          do: :reset,
          else: {:error, :reset_not_enough}

      {:error, {:not_exclusive, _blockers}} ->
        {:error, :blocked}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  @doc """
  Whether `user` can be given earlier guest orders: core's proof that the
  holder has the address (`CoreEmailProof.proven?/2`, which takes `opts`), on
  an account that may sign in (not a service or managed one, not deactivated).
  """
  @spec proven_account?(term(), keyword()) :: boolean()
  def proven_account?(user, opts \\ [])

  def proven_account?(%User{} = user, opts),
    do: Auth.may_sign_in?(user) and CoreEmailProof.proven?(user, opts)

  def proven_account?(_user, _opts), do: false

  @doc """
  The order a link was for, once it has an owner, whether the link itself or a
  proof put it there: `{:ok, order}` for the holder of that link's token,
  `:error` for anything else. Expiry is not asked, as this lets nothing be
  done.
  """
  @spec attached_order(String.t(), String.t()) :: {:ok, struct()} | :error
  def attached_order(order_uuid, token) do
    with {:ok, uuid} <- cast_uuid(order_uuid),
         true <- is_binary(token),
         %{user_uuid: owner, trashed_at: nil, metadata: %{@used_key => claim}} = order
         when not is_nil(owner) <- repo().get(Billing.Order, uuid),
         true <- matches?(claim, order, token) do
      {:ok, order}
    else
      _ -> :error
    end
  end

  @doc """
  Attaches one earlier guest order to the account whose holder proved the
  order's address after the order was placed (`proven_account?/2`), with no
  link involved. Everything is read again under the locks a redemption takes,
  so it is safe to call twice or beside one. The `shop_attach_guest_orders`
  switch is the caller's to read.

  The order must have been placed by the shop's checkout with no account
  (`metadata["guest_account"]` is `"login_link"` or `"none"`), never attached
  before, not trashed, without an owner, and carry the account's email. So an
  order that lost a deleted account's owner stays without one: a signed-in
  buyer's has no such mark, and `"confirm"` marks the orders an earlier
  release put on a stub account. `:ok`, or `:skipped`, which writes nothing;
  `{:error, reason}` when billing would not write the order (`:invoices_busy`
  after the retries), with nothing written either.
  """
  @spec attach_earlier_order(String.t(), String.t()) :: :ok | :skipped | {:error, term()}
  def attach_earlier_order(order_uuid, user_uuid) do
    case transaction_retrying(fn -> attach_earlier_locked(order_uuid, user_uuid) end) do
      {:ok, {:ok, order, user}} -> log_attached(order, user)
      {:ok, :skipped} -> :skipped
      {:error, _reason} = error -> error
    end
  end

  # An invoice made for the order while it was being locked (`lock_order/1`, or
  # billing's own check) may be held by a payment that waits for the order.
  # Rolling back lets it through, and the whole transaction runs again.
  defp transaction_retrying(fun, retries \\ @busy_retries) do
    case repo().transaction(fun) do
      {:error, :invoices_busy} when retries > 0 ->
        Process.sleep(@busy_wait_ms)
        transaction_retrying(fun, retries - 1)

      result ->
        result
    end
  end

  # A changeset quotes the values it was given: only its field names are logged.
  defp refusal(%Ecto.Changeset{errors: errors}), do: inspect(Keyword.keys(errors))
  defp refusal(reason), do: inspect(reason)

  # Same lock order as a redemption: the address, the invoices, the order.
  defp attach_earlier_locked(uuid, user_uuid) do
    with %{} = unlocked <- repo().get(Billing.Order, uuid),
         email when is_binary(email) <- order_email(unlocked) do
      lock_address(email)
      order = lock_order(uuid)
      user = Auth.get_user(user_uuid)

      # Placed before the proof: a later order that only types the address
      # waits for the next one.
      if earlier_guest_order?(order) and proven_account?(user, after: order.inserted_at) and
           holds_address?(user, order) do
        give_earlier(order, user)
      else
        :skipped
      end
    else
      _ -> :skipped
    end
  end

  defp give_earlier(order, user) do
    case attach(order, user, nil) do
      :ok -> {:ok, order, user}
      :refused -> :skipped
    end
  end

  defp earlier_guest_order?(%{user_uuid: nil, trashed_at: nil, metadata: metadata})
       when is_map(metadata) do
    metadata["source"] == "shop_checkout" and
      metadata["guest_account"] in ["login_link", "none"] and
      is_nil(metadata["guest_account_claimed_at"])
  end

  defp earlier_guest_order?(_order), do: false

  defp holds_address?(%{email: email}, order) when is_binary(email),
    do: order_email(order) == email |> String.trim() |> String.downcase()

  defp holds_address?(_user, _order), do: false

  # The link is checked on the unlocked order first, so a wrong or stale one
  # takes no lock; the address is read from it for the locks (per address and
  # per order), and the link is checked again under them.
  defp redeem_locked(uuid, token) do
    # A wrong or stale link is answered before any lock is taken.
    with %{} = unlocked <- repo().get(Billing.Order, uuid),
         true <- live?(unlocked, token),
         email when is_binary(email) <- order_email(unlocked) do
      lock_address(email)
      order = lock_order(uuid)

      if is_nil(order) or not live?(order, token) do
        {:error, :invalid}
      else
        decide(order)
      end
    else
      _ -> {:error, :invalid}
    end
  end

  defp decide(order) do
    case account_for(order) do
      {:ok, user, created?} ->
        give(order, user, created?)

      :refused ->
        refuse(order)

      # The link is kept: it works once the password has been reset.
      :reset_required ->
        {:error, :reset_required}
    end
  end

  defp give(order, user, created?) do
    case attach(order, user, user.uuid) do
      :ok -> {:ok, user, %{order | user_uuid: user.uuid}, created?}
      :refused -> refuse(order)
    end
  end

  # The address's account is not one to give the order to: the link is spent.
  defp refuse(order) do
    spend(order)
    {:error, :unavailable}
  end

  # Two orders for one new address, used together, would both find no account
  # and race on the insert (an aborted transaction, a 500).
  defp lock_address(email) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["guest_account_claim:" <> email])
  end

  # Locked as billing takes them: the invoices by uuid, then the order. An
  # invoice made between the two would be locked under the order, against a
  # payment that holds it and waits for the order, so the transaction starts
  # over (`:invoices_busy`). None can be added once the order is held: its
  # foreign key waits for that lock.
  defp lock_order(order_uuid) do
    invoices = from(i in Billing.Invoice, where: i.order_uuid == ^order_uuid, select: i.uuid)
    held = repo().all(from(i in invoices, order_by: i.uuid, lock: "FOR UPDATE"))
    order = repo().one(from(o in Billing.Order, where: o.uuid == ^order_uuid, lock: "FOR UPDATE"))

    if repo().all(invoices) -- held != [], do: repo().rollback(:invoices_busy)

    order
  end

  # The account the order may go to, decided now, from the order's own email.
  defp account_for(order) do
    case order_email(order) do
      nil -> :refused
      email -> classify(Auth.get_user_by_email(email), order, email)
    end
  end

  # No account yet: one is made only while the site takes new accounts
  # (core's `allow_registration`, which every flow that creates accounts must
  # respect), also when registration closed after the link went.
  defp classify(nil, order, email) do
    if registration_open?(), do: create_account(order, email), else: :refused
  end

  defp classify(%User{} = user, _order, email), do: classify_existing(user, email)

  defp create_account(order, email) do
    attrs = %{
      email: email,
      first_name: order.billing_snapshot["first_name"],
      last_name: order.billing_snapshot["last_name"]
    }

    case Auth.create_guest_user(attrs) do
      {:ok, user} -> confirm(user, true)
      # Somebody got there first, between the lookup and the insert.
      _ -> :refused
    end
  end

  # Whoever may not be signed in (a service or managed account, a deactivated
  # one) is given nothing: the buyer is signed in right after.
  defp classify_existing(user, email) do
    cond do
      not Auth.may_sign_in?(user) ->
        :refused

      not is_nil(user.confirmed_at) ->
        classify_confirmed(user)

      # Unconfirmed: only an account guest checkout made (random password, its
      # `source` stamp, and an order of its own placed under this very
      # address) is ours to confirm.
      PhoenixKitEcommerce.guest_checkout_account?(user) and
          String.downcase(user.email) == email ->
        confirm(user, false)

      true ->
        :refused
    end
  end

  # Confirmed says nothing about who else can enter the account: somebody may
  # have registered it with this address and their own password. Only an account
  # nobody else can enter is given the order; its holder's use of the link is
  # then recorded as a proof.
  defp classify_confirmed(user) do
    if CoreEmailProof.exclusive?(user), do: confirm(user, false), else: :reset_required
  end

  # The proof is the link; this is the call core's own magic link and OAuth
  # confirm with: on an unconfirmed account it also revokes its tokens and
  # rotates its password.
  defp confirm(user, created?) do
    case CoreEmailProof.confirm(user) do
      {:ok, confirmed} -> {:ok, confirmed, created?}
      {:error, _reason} -> :refused
    end
  end

  # Gives the order its user, inside the caller's transaction, which holds the
  # invoices and then the order (that order, never the other way round: billing
  # would deadlock with a payment). Billing does it where it has a function for
  # that (it logs and broadcasts); for an older billing the shop writes the rows.
  # `actor_uuid` is the buyer for a link, nil for a job. `:refused` when billing
  # will not give orders to this account; any other refusal rolls back.
  defp attach(order, user, actor_uuid) do
    marks = claim_marks(order.metadata)

    case billing_assign() do
      nil ->
        write_owner(order, user, marks)

      assign ->
        case assign.(order.uuid, user.uuid, actor_uuid: actor_uuid, metadata: marks) do
          {:ok, _order} -> :ok
          {:error, :user_not_assignable} -> :refused
          {:error, reason} -> repo().rollback(reason)
        end
    end
  end

  # `config :phoenix_kit_ecommerce, :billing_assign_user` is for the tests:
  # `false` reads as a billing without the function, a function stands in for it.
  defp billing_assign do
    case Application.get_env(:phoenix_kit_ecommerce, :billing_assign_user, true) do
      stand_in when is_function(stand_in, 3) ->
        stand_in

      false ->
        nil

      true ->
        if Code.ensure_loaded?(Billing) and function_exported?(Billing, :assign_order_user, 3),
          do: &billing(:assign_order_user, [&1, &2, &3])
    end
  end

  # Through `apply/3`: the function is missing from the oldest billing this
  # package takes.
  defp billing(function, arguments), do: apply(Billing, function, arguments)

  # What the order keeps of its claim: when it got an owner and, in place of the
  # live link, the link's hashes, so a later use of it (a double submit, or after
  # a proof brought the order) can say where the order went. `nil` removes a key.
  defp claim_marks(metadata) do
    claimed_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    marks = %{"guest_account_claimed_at" => claimed_at, @key => nil}

    case metadata do
      %{@key => %{} = claim} -> Map.put(marks, @used_key, Map.take(claim, ~w(hash email_hash)))
      _ -> marks
    end
  end

  defp write_owner(order, user, marks) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # `user_uuid` is one of billing's revision fields: bump the revision, as
    # `Order.changeset/2` would, so a synced system learns the buyer changed.
    metadata =
      marks
      |> Enum.reduce(order.metadata, fn
        {key, nil}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)
      |> Map.put("revision", Billing.Order.revision(order) + 1)

    from(o in Billing.Order, where: o.uuid == ^order.uuid)
    |> repo().update_all(set: [user_uuid: user.uuid, metadata: metadata, updated_at: now])

    # The invoices of the accountless order, and the payments recorded on them
    # before it had an owner, are the buyer's now too.
    invoices = from(i in Billing.Invoice, where: i.order_uuid == ^order.uuid, select: i.uuid)

    from(t in Billing.Transaction,
      where: is_nil(t.user_uuid) and t.invoice_uuid in subquery(invoices)
    )
    |> repo().update_all(set: [user_uuid: user.uuid])

    from(i in Billing.Invoice, where: i.order_uuid == ^order.uuid and is_nil(i.user_uuid))
    |> repo().update_all(set: [user_uuid: user.uuid])

    :ok
  end

  # The audit trail carries no PII: uuids and a flag.
  defp log_claimed(order, user, created?) do
    Activity.log("shop.guest_account_claimed",
      mode: "auto",
      actor_uuid: user.uuid,
      resource_type: "order",
      resource_uuid: order.uuid,
      target_uuid: user.uuid,
      metadata: %{"account_created" => created?}
    )

    :ok
  end

  # A job did this, so no actor. No `target_uuid` either: core turns a target
  # that is not the actor into a notification, one per order.
  defp log_attached(order, user) do
    Activity.log("shop.guest_order_attached",
      mode: "auto",
      resource_type: "order",
      resource_uuid: order.uuid,
      metadata: %{"trigger" => "email_proof", "user_uuid" => user.uuid}
    )

    :ok
  end

  defp spend(order) do
    from(o in Billing.Order, where: o.uuid == ^order.uuid)
    |> repo().update_all(set: [metadata: Map.delete(order.metadata, @key)])

    :ok
  end

  defp live?(%{user_uuid: nil, trashed_at: nil, metadata: %{@key => claim}} = order, token)
       when is_map(claim) and is_binary(token) do
    with expires when is_binary(expires) <- claim["expires_at"],
         {:ok, at, _offset} <- DateTime.from_iso8601(expires),
         :gt <- DateTime.compare(at, DateTime.utc_now()) do
      matches?(claim, order, token)
    else
      _ -> false
    end
  end

  defp live?(_order, _token), do: false

  # `token` is the one of this claim, mailed to the order's current address.
  defp matches?(%{"hash" => hash, "email_hash" => email_hash}, order, token)
       when is_binary(hash) and is_binary(email_hash) do
    Plug.Crypto.secure_compare(email_hash, hash_email(order_email(order))) and
      Plug.Crypto.secure_compare(hash, hash_token(token))
  end

  defp matches?(_claim, _order, _token), do: false

  defp order_email(%{billing_snapshot: %{"email" => email}}) when is_binary(email) do
    case email |> String.trim() |> String.downcase() do
      "" -> nil
      email -> email
    end
  end

  defp order_email(_order), do: nil

  # The token goes on the order as a hash with its expiry; the clear value
  # goes into the email and nowhere else.
  defp issue(order, email) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    expires =
      DateTime.utc_now()
      |> DateTime.add(lifetime_minutes() * 60, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    claim = %{
      "hash" => hash_token(token),
      "expires_at" => expires,
      "email_hash" => hash_email(email)
    }

    case put_claim(order, claim) do
      :ok -> {:ok, token}
      :error -> {:error, :not_stored}
    end
  end

  defp forget(order), do: put_claim(order, nil)

  # One key of the order's metadata, under the row lock: the order email's job
  # writes its marks at the same moment.
  defp put_claim(order, claim) do
    {:ok, :ok} =
      repo().transaction(fn ->
        current =
          repo().one!(from(o in Billing.Order, where: o.uuid == ^order.uuid, lock: "FOR UPDATE"))

        metadata =
          if claim,
            do: Map.put(current.metadata || %{}, @key, claim),
            else: Map.delete(current.metadata || %{}, @key)

        from(o in Billing.Order, where: o.uuid == ^order.uuid)
        |> repo().update_all(set: [metadata: metadata])

        :ok
      end)

    :ok
  rescue
    _ -> :error
  end

  # What the link was mailed to, as a hash: the claim is good only while the
  # order's email is still that address.
  defp hash_email(email) when is_binary(email), do: hash_token("email:" <> email)
  defp hash_email(_none), do: ""

  defp hash_token(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  # The core's sign-in link email, the one its template and translations
  # already cover: it is a link that signs the reader in. The recipient is the
  # account when there is one (its language), else just the address.
  defp deliver(order, email, token, language) do
    user = Auth.get_user_by_email(email) || %User{email: email}
    locale = RecipientLocale.for_mail(if(user.uuid, do: user, else: email), language)

    url =
      RecipientLocale.in_locale(locale, fn ->
        Routes.url("/checkout/account/#{order.uuid}/#{token}", locale: :none)
      end)

    case PhoenixKit.Mailer.send_magic_link_email(user, url, locale: locale) do
      {:error, reason} ->
        # The reason may quote the address: log the order, not the reason.
        Logger.error(
          "[Shop] order #{order.order_number}: guest account link not delivered (#{reason_kind(reason)})"
        )

        :error

      _sent ->
        :ok
    end
  end

  # What failed and where. Not the message, the thrown value or the arguments in
  # the trace: any of them can hold the buyer's address or the link's token.
  defp log_link_failed(order, what, stacktrace) do
    frames =
      Enum.map(stacktrace, fn
        {module, function, args, location} when is_list(args) ->
          {module, function, length(args), location}

        {fun, args, location} when is_list(args) ->
          {fun, length(args), location}

        frame ->
          frame
      end)

    Logger.error(
      "[Shop] order #{order.order_number}: guest account link failed: #{what}\n" <>
        Exception.format_stacktrace(frames)
    )
  end

  defp reason_kind(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_kind({kind, _detail}) when is_atom(kind), do: Atom.to_string(kind)
  defp reason_kind(_reason), do: "error"

  defp warn_without_ip(nil) do
    key = {__MODULE__, :without_ip}

    if :persistent_term.get(key, false) != true do
      :persistent_term.put(key, true)

      Logger.warning(
        "[Shop] a guest account link was asked without the buyer's IP address " <>
          "(`:ip_address` of `convert_cart_to_order/2`): core's per-IP limit does not apply to it"
      )
    end

    :ok
  end

  defp warn_without_ip(_ip), do: :ok

  defp cast_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  defp cast_uuid(_value), do: :error

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
