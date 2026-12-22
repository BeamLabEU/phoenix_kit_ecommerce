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
  - a confirmed account holds it: the order is attached to that account. On a
    core that records proofs of an address (`CoreEmailProof`), only when the
    account's own proof is exclusive; otherwise somebody else may be able to
    enter it, so nothing is changed, the link stays live, and the buyer is
    asked to reset the password first (`{:error, :reset_required}`);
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
  transactions recorded before it, and the invoices' own. Billing has no
  function that moves a confirmed or paid order to a user (`update_order/2`
  refuses anything past draft or pending), so these are locked `update_all`s.
  `shop.guest_account_claimed` goes to the activity log after the commit.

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
      Logger.error(
        "[Shop] order #{order.order_number}: guest account link failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      "refused"
  catch
    kind, value ->
      Logger.error(
        "[Shop] order #{order.order_number}: guest account link failed: " <>
          Exception.format(kind, value, __STACKTRACE__)
      )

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
  """
  @spec redeem(String.t(), String.t()) ::
          {:ok, struct(), struct()} | {:error, :invalid | :unavailable | :reset_required}
  def redeem(order_uuid, token) do
    with true <- PhoenixKitWeb.Users.Auth.magic_link_login_enabled?(),
         {:ok, uuid} <- cast_uuid(order_uuid),
         true <- is_binary(token) do
      {:ok, result} = repo().transaction(fn -> redeem_locked(uuid, token) end)

      case result do
        {:ok, user, order, created?} ->
          log_claimed(order, user, created?)
          {:ok, user, order}

        {:error, _reason} = error ->
          error
      end
    else
      _ -> {:error, :invalid}
    end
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
  """
  @spec reset_and_redeem(String.t(), String.t()) ::
          {:ok, struct(), struct()}
          | {:error, :invalid | :unavailable | :reset_required | :blocked | :reset_not_enough}
  def reset_and_redeem(order_uuid, token) do
    with true <- PhoenixKitWeb.Users.Auth.magic_link_login_enabled?(),
         {:ok, order} <- peek(order_uuid, token) do
      case reset_account(order) do
        :untouched -> redeem(order_uuid, token)
        :reset -> redeem_after_reset(order_uuid, token)
        {:error, _reason} = error -> error
      end
    else
      false -> {:error, :invalid}
      {:error, _reason} = error -> error
    end
  end

  # Core can reset and still not call the account proven (a module that cannot
  # say what it holds, a credential added meanwhile). Everything is gone by
  # now, so whatever stops the claim is answered as that.
  defp redeem_after_reset(order_uuid, token) do
    case redeem(order_uuid, token) do
      {:ok, _user, _order} = claimed -> claimed
      {:error, _reason} -> {:error, :reset_not_enough}
    end
  end

  @doc """
  What the buyer may be offered for the account of the order's address:
  `:offer` (end every way in and add the order), `{:blocked, blockers}` (that
  would not prove the account, so it is not offered), or `:none` (no account
  that needs it, or a core that cannot say). Changes nothing.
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
    CoreEmailProof.reset_available?() and Auth.may_sign_in?(user) and
      not CoreEmailProof.exclusive?(user)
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
  release put on a stub account. `:ok`, or `:skipped`, which writes nothing.
  """
  @spec attach_earlier_order(String.t(), String.t()) :: :ok | :skipped
  def attach_earlier_order(order_uuid, user_uuid) do
    {:ok, result} = repo().transaction(fn -> attach_earlier_locked(order_uuid, user_uuid) end)

    case result do
      {:ok, order, user} -> log_attached(order, user)
      :skipped -> :skipped
    end
  end

  # Same lock order as a redemption: the address, the invoices, the order.
  defp attach_earlier_locked(uuid, user_uuid) do
    with %{} = unlocked <- repo().get(Billing.Order, uuid),
         email when is_binary(email) <- order_email(unlocked) do
      lock_address(email)
      lock_invoices(uuid)

      order = repo().one(from(o in Billing.Order, where: o.uuid == ^uuid, lock: "FOR UPDATE"))
      user = Auth.get_user(user_uuid)

      # Placed before the proof: a later order that only types the address
      # waits for the next one.
      if earlier_guest_order?(order) and proven_account?(user, after: order.inserted_at) and
           holds_address?(user, order) do
        attach(order, user)
        {:ok, order, user}
      else
        :skipped
      end
    else
      _ -> :skipped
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
      lock_invoices(uuid)

      order = repo().one(from(o in Billing.Order, where: o.uuid == ^uuid, lock: "FOR UPDATE"))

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
        attach(order, user)
        {:ok, user, %{order | user_uuid: user.uuid}, created?}

      :refused ->
        spend(order)
        {:error, :unavailable}

      # The link is kept: it works once the password has been reset.
      :reset_required ->
        {:error, :reset_required}
    end
  end

  # Two orders for one new address, used together, would both find no account
  # and race on the insert (an aborted transaction, a 500).
  defp lock_address(email) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["guest_account_claim:" <> email])
  end

  # Billing locks an order's invoices before the order.
  defp lock_invoices(order_uuid) do
    repo().all(
      from(i in Billing.Invoice,
        where: i.order_uuid == ^order_uuid,
        order_by: i.uuid,
        select: i.uuid,
        lock: "FOR UPDATE"
      )
    )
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
  # have registered it with this address and their own password. Where core can
  # tell, only an account nobody else can enter is given the order; its holder's
  # use of the link is then recorded as a proof. An older core cannot tell.
  defp classify_confirmed(user) do
    cond do
      not CoreEmailProof.available?() -> {:ok, user, false}
      CoreEmailProof.exclusive?(user) -> confirm(user, false)
      true -> :reset_required
    end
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

  defp attach(order, user) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # `user_uuid` is one of billing's revision fields: bump the revision, as
    # `Order.changeset/2` would, so a synced system learns the buyer changed.
    metadata =
      order.metadata
      |> remember_link()
      |> Map.delete(@key)
      |> Map.put("guest_account_claimed_at", DateTime.to_iso8601(now))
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

  # The live link goes; its hashes stay under another key, so a later use of it
  # (a double submit, or after a proof brought the order) can say where the
  # order went.
  defp remember_link(%{@key => %{} = claim} = metadata),
    do: Map.put(metadata, @used_key, Map.take(claim, ~w(hash email_hash)))

  defp remember_link(metadata), do: metadata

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
