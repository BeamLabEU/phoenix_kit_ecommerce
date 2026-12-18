defmodule PhoenixKitEcommerce.GuestAccountClaim do
  @moduledoc """
  The account of a guest who asked for one under `shop_guest_account_mode:
  "opt_in"`, made only once the buyer has shown they own the address.

  Nothing is made or attached at checkout. The order is placed with no user,
  and one email goes to the typed address with a link that carries a secret
  only that inbox holds. Using it is the proof, and only then (`redeem/2`):

  - no account holds the address: one is made, confirmed, and the order is
    attached to it;
  - a confirmed account holds it: the order is attached to that account;
  - an unconfirmed account that checkout itself made (a random password
    nobody knows) holds it: it is confirmed, and the order is attached;
  - anything else, an unconfirmed account somebody *registered* (its creator
    knows the password), a service account: nothing is confirmed, attached or
    signed in, and the order stays without an account.

  The decision is taken at redemption, not when the link is sent, because
  somebody can register the address in between. The link is sent to every
  address alike, whatever holds it, so neither the page nor the mail's
  existence says anything about the address.

  The order is attached to the account that holds *the order's own email*,
  never to whoever happens to be signed in in that browser.

  ## The token

  32 random bytes, kept on the order as a SHA-256 hash with an expiry
  (`metadata["guest_account_claim"]`), never stored in the clear. It is
  single-use: the order row is locked, the hash checked, and the key removed in
  the same transaction that attaches the order. The link opens a page that
  changes nothing (mail scanners follow links); a form on it posts the
  redemption.

  The link lives `lifetime_minutes/0`
  (`config :phoenix_kit_ecommerce, :guest_account_link_minutes`, 60 by default).
  """

  import Ecto.Query, warn: false

  require Logger

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User
  alias PhoenixKit.Users.RateLimiter
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing

  @key "guest_account_claim"
  @default_minutes 60

  @doc "How long a link lives, in minutes."
  @spec lifetime_minutes() :: pos_integer()
  def lifetime_minutes do
    case Application.get_env(:phoenix_kit_ecommerce, :guest_account_link_minutes) do
      minutes when is_integer(minutes) and minutes > 0 -> minutes
      _ -> @default_minutes
    end
  end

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
         {:ok, token} <- issue(order) do
      case deliver(email, order.uuid, token, opts[:language]) do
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
  Uses the link: decides the account (see the moduledoc), attaches the order
  to it and consumes the token, in one transaction.

  - `{:ok, user, order}`: the buyer proved the address; `user` holds the
    order now.
  - `{:error, :unavailable}`: the link was good, but the address belongs to an
    account that must not be confirmed or given this order. The link is spent;
    the order stays without an account.
  - `{:error, :invalid}`: unknown, used or expired link, or passwordless
    sign-in is off.
  """
  @spec redeem(String.t(), String.t()) ::
          {:ok, struct(), struct()} | {:error, :invalid | :unavailable}
  def redeem(order_uuid, token) do
    with true <- PhoenixKitWeb.Users.Auth.magic_link_login_enabled?(),
         {:ok, uuid} <- cast_uuid(order_uuid),
         true <- is_binary(token) do
      {:ok, result} = repo().transaction(fn -> redeem_locked(uuid, token) end)
      result
    else
      _ -> {:error, :invalid}
    end
  end

  defp redeem_locked(uuid, token) do
    order = repo().one(from(o in Billing.Order, where: o.uuid == ^uuid, lock: "FOR UPDATE"))

    if is_nil(order) or not live?(order, token) do
      {:error, :invalid}
    else
      case account_for(order) do
        {:ok, user} ->
          attach(order, user)
          {:ok, user, %{order | user_uuid: user.uuid}}

        :refused ->
          spend(order)
          {:error, :unavailable}
      end
    end
  end

  # The account the order may go to, decided now, from the order's own email.
  defp account_for(order) do
    case order_email(order) do
      nil -> :refused
      email -> classify(Auth.get_user_by_email(email), order, email)
    end
  end

  defp classify(nil, order, email) do
    attrs = %{
      email: email,
      first_name: order.billing_snapshot["first_name"],
      last_name: order.billing_snapshot["last_name"]
    }

    case Auth.create_guest_user(attrs) do
      {:ok, user} -> confirm(user)
      # Somebody got there first, between the lookup and the insert.
      _ -> :refused
    end
  end

  # Whoever may not be signed in (a service or managed account, a deactivated
  # one) is given nothing: the buyer is signed in right after.
  defp classify(%User{} = user, _order, email) do
    cond do
      not Auth.may_sign_in?(user) -> :refused
      not is_nil(user.confirmed_at) -> {:ok, user}
      # Unconfirmed: only an account guest checkout made (random password, its
      # `source` stamp, and an order of its own placed under this very
      # address) is ours to confirm.
      PhoenixKitEcommerce.guest_checkout_account?(user) and user.email == email -> confirm(user)
      true -> :refused
    end
  end

  defp confirm(user) do
    case Auth.admin_confirm_user(user) do
      {:ok, confirmed} -> {:ok, confirmed}
      {:error, _reason} -> :refused
    end
  end

  defp attach(order, user) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    metadata =
      order.metadata
      |> Map.delete(@key)
      |> Map.put("guest_account_claimed_at", DateTime.to_iso8601(now))

    from(o in Billing.Order, where: o.uuid == ^order.uuid)
    |> repo().update_all(set: [user_uuid: user.uuid, metadata: metadata, updated_at: now])

    # An invoice made for the accountless order is the buyer's now too.
    from(i in Billing.Invoice, where: i.order_uuid == ^order.uuid and is_nil(i.user_uuid))
    |> repo().update_all(set: [user_uuid: user.uuid])

    :ok
  end

  defp spend(order) do
    from(o in Billing.Order, where: o.uuid == ^order.uuid)
    |> repo().update_all(set: [metadata: Map.delete(order.metadata, @key)])

    :ok
  end

  defp live?(%{user_uuid: nil, trashed_at: nil, metadata: %{@key => claim}}, token)
       when is_map(claim) and is_binary(token) do
    with hash when is_binary(hash) <- claim["hash"],
         expires when is_binary(expires) <- claim["expires_at"],
         {:ok, at, _offset} <- DateTime.from_iso8601(expires),
         :gt <- DateTime.compare(at, DateTime.utc_now()) do
      Plug.Crypto.secure_compare(hash, hash_token(token))
    else
      _ -> false
    end
  end

  defp live?(_order, _token), do: false

  defp order_email(%{billing_snapshot: %{"email" => email}}) when is_binary(email) do
    case email |> String.trim() |> String.downcase() do
      "" -> nil
      email -> email
    end
  end

  defp order_email(_order), do: nil

  # The token goes on the order as a hash with its expiry; the clear value
  # goes into the email and nowhere else.
  defp issue(order) do
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    expires =
      DateTime.utc_now()
      |> DateTime.add(lifetime_minutes() * 60, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    claim = %{"hash" => hash_token(token), "expires_at" => expires}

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

  defp hash_token(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

  # The core's sign-in link email, the one its template and translations
  # already cover: it is a link that signs the reader in. The recipient is the
  # account when there is one (its language), else just the address.
  defp deliver(email, order_uuid, token, language) do
    user = Auth.get_user_by_email(email) || %User{email: email}
    locale = RecipientLocale.for_mail(if(user.uuid, do: user, else: email), language)

    url =
      RecipientLocale.in_locale(locale, fn ->
        Routes.url("/checkout/account/#{order_uuid}/#{token}", locale: :none)
      end)

    case PhoenixKit.Mailer.send_magic_link_email(user, url, locale: locale) do
      {:error, reason} ->
        Logger.error("[Shop] guest account link not delivered: " <> inspect(reason))
        :error

      _sent ->
        :ok
    end
  end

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
