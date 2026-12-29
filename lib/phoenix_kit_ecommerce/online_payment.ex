defmodule PhoenixKitEcommerce.OnlinePayment do
  @moduledoc """
  Hands a placed order whose payment option is online (Stripe, PayPal, ...)
  to billing for payment.

  Billing owns the invoice and the provider session; this module only asks
  `PhoenixKitBilling.start_order_payment/2` for a checkout URL and says
  whether an order is waiting for the money. The payment itself is confirmed
  by the provider's webhook through billing, never by the shopper returning
  to the shop.

  ## Older billing

  `start_order_payment/2` is looked up with `function_exported?/3`, so a
  host on a billing that lacks it keeps today's behaviour exactly: the order
  is placed and nothing is started (`supported?/0` is `false`, `awaiting?/1`
  is `false`, so no notification is held back either).

  The billing module is read from the `:online_payment_module` application
  env (default `PhoenixKitBilling`), the seam the tests use.

  ## Options billing cannot take

  An online option can name a provider billing cannot open a checkout page
  for, or one that does not take the currency of the cart. Such an option is
  not offered at checkout, not accepted on a cart or at conversion, and not
  retried on the order page (`checkout_supported?/2`). A billing without
  `Providers.hosted_checkout?/1` and `Providers.supports_currency?/2` (they
  came in 0.32) supports them all. The providers module is read from
  `:billing_providers_module` (default `PhoenixKitBilling.Providers`).

  A provider that is switched off or has no credentials
  (`Providers.provider_enabled?/1`), or whose name billing does not know, takes
  no new order either, on a billing that can start payments at all. An order
  already placed keeps "Pay now": the provider may be back, and billing says
  "not available right now" until then.
  """

  require Logger

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Translations
  alias PhoenixKitEcommerce.Web.Helpers

  @unpaid ~w(draft pending confirmed)

  @doc """
  The origin (`scheme://host[:port]`) for `start/3`'s `:origin`, from the request
  a LiveView socket is connected on; `nil` when it is not known or not trusted.

  On a connected mount the socket's `host_uri` comes from the `url` the client
  sends in the join, so the client's host is only used to PICK one of the
  origins the site itself serves: the endpoint's URL, `Routes.base_url/0`, or
  the canonical host of the page's language (on the scheme of the site base).
  What is returned is that origin as the site writes it, never the client's
  spelling of scheme, case or port. Any other host answers `nil`, and `start/3`
  then uses `Routes.base_url/0`, so a forged host cannot make the provider send
  the shopper (and the order link) to another site.
  """
  @spec origin(Phoenix.LiveView.Socket.t()) :: String.t() | nil
  def origin(%{host_uri: %URI{host: host}} = socket) when is_binary(host) do
    wanted = String.downcase(host)

    Enum.find_value(trusted_origins(socket), fn {trusted_host, origin} ->
      if trusted_host == wanted, do: origin
    end)
  end

  def origin(_socket), do: nil

  # `{host, origin}` of every origin the site serves.
  defp trusted_origins(socket) do
    assigns = Map.get(socket, :assigns, %{})
    base = Routes.base_url()
    scheme = base |> URI.parse() |> Map.get(:scheme) |> Kernel.||("https")

    # The language the return URLs are built in (`Helpers.page_path/3`).
    languages =
      case assigns[:current_locale] do
        language when is_binary(language) -> [language]
        _ -> [Translations.default_language()]
      end

    canonical =
      for language <- languages,
          host_port = Routes.canonical_host(language),
          is_binary(host_port),
          do: scheme <> "://" <> host_port

    for url <- [endpoint_url(socket), base | canonical],
        is_binary(url),
        %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) <-
          [URI.parse(url)] do
      {String.downcase(host), String.trim_trailing(url, "/")}
    end
  end

  defp endpoint_url(%{endpoint: endpoint}) when is_atom(endpoint) and not is_nil(endpoint) do
    if function_exported?(endpoint, :url, 0), do: endpoint.url()
  end

  defp endpoint_url(_socket), do: nil

  @doc "Whether the installed billing can start an order's payment."
  @spec supported?() :: boolean()
  def supported? do
    module = billing_module()
    Code.ensure_loaded?(module) and function_exported?(module, :start_order_payment, 2)
  end

  @doc """
  Whether payment `option` can take a new order: its provider is switched on and
  configured, billing can open a hosted checkout for it and take `currency`
  through it (`nil` leaves the currency out). Offline options, and `nil`, are
  always supported.
  """
  @spec checkout_supported?(map() | nil, String.t() | nil) :: boolean()
  def checkout_supported?(option, currency \\ nil)

  def checkout_supported?(%{type: "online", provider: provider}, currency)
      when is_binary(provider),
      do: provider_ready?(provider) and provider_takes?(provider, currency)

  def checkout_supported?(_option, _currency), do: true

  # What a provider can do at all, switched on or not.
  defp provider_takes?(provider, currency) do
    known_to_billing?(provider) and provider_allows?(:hosted_checkout?, [provider]) and
      (is_nil(currency) or provider_allows?(:supports_currency?, [provider, currency]))
  end

  # Billing refuses to start a payment through a provider that is switched off or
  # lacks its credentials. A billing that cannot start payments leaves the
  # option as the shop's own choice.
  defp provider_ready?(provider),
    do:
      not (supported?() and providers_export?(:provider_enabled?, 1)) or
        provider_enabled?(provider)

  defp provider_enabled?(provider) do
    case known_provider(provider) do
      nil -> false
      known -> providers_module().provider_enabled?(known)
    end
  rescue
    error ->
      Logger.warning(
        "[Shop] could not ask billing about the provider #{inspect(provider)}: " <>
          inspect(error.__struct__)
      )

      false
  end

  # Billing's `supports_currency?/2` raises on a name it has never heard of.
  defp known_to_billing?(provider),
    do:
      not (supported?() and providers_export?(:all_providers, 0)) or
        known_provider(provider) != nil

  # The name comes from a stored row, so it is looked up among billing's own
  # rather than turned into an atom.
  defp known_provider(name),
    do: Enum.find(providers_module().all_providers(), &(to_string(&1) == name))

  # A billing that lacks the function has no such rule.
  defp provider_allows?(function, args) do
    not providers_export?(function, length(args)) or apply(providers_module(), function, args)
  end

  defp providers_export?(function, arity) do
    module = providers_module()
    Code.ensure_loaded?(module) and function_exported?(module, function, arity)
  end

  @doc """
  Whether the shop has active payment options and billing can take a payment in
  `currency` with none of them. A shop with no options at all answers `false`.
  """
  @spec none_supported?([map()], String.t() | nil) :: boolean()
  def none_supported?(active_options, currency),
    do: active_options != [] and not Enum.any?(active_options, &checkout_supported?(&1, currency))

  @doc """
  The online options among `active_options` that checkout does not offer for a
  payment in `currency` (see `checkout_supported?/2`): the shop's admin pages warn
  by these, since only the buyer meets the refusal at checkout.
  """
  @spec unusable_online_options([map()], String.t() | nil) :: [map()]
  def unusable_online_options(active_options, currency),
    do:
      Enum.filter(
        active_options,
        &(Map.get(&1, :type) == "online" and not checkout_supported?(&1, currency))
      )

  @doc """
  Whether `cart` has something to pay at checkout and none of `active_options`
  can take it. The cart and checkout pages warn by this and conversion refuses by
  it.
  """
  @spec blocked?(map(), [map()]) :: boolean()
  def blocked?(cart, active_options),
    do: payment_due?(cart.total, cart.items) and none_supported?(active_options, cart.currency)

  @doc """
  Whether `cart` has something to pay at checkout, holds no payment option and one
  of `active_options` could take it: the buyer has not chosen yet.
  """
  @spec choice_missing?(map(), [map()]) :: boolean()
  def choice_missing?(%{payment_option_uuid: nil} = cart, active_options),
    do:
      payment_due?(cart.total, cart.items) and
        Enum.any?(active_options, &checkout_supported?(&1, cart.currency))

  def choice_missing?(_cart, _active_options), do: false

  @doc """
  Whether billing can still take the payment of an order placed with its payment
  option, in the order's currency. A provider switched off since is not asked
  about here: see the moduledoc. An order placed with an online option that has
  since been deleted, or made an offline one, cannot be paid online: billing has
  no provider to ask. A switched-off option still names one.
  """
  @spec order_checkout_supported?(map()) :: boolean()
  def order_checkout_supported?(%{payment_option_uuid: uuid} = order) when is_binary(uuid) do
    case Billing.get_payment_option(uuid) do
      %{type: "online", provider: provider} when is_binary(provider) ->
        provider_takes?(provider, Map.get(order, :currency))

      %{type: "online"} ->
        true

      _offline_or_gone ->
        not online?(order)
    end
  end

  # Deleting the option nils the order's reference; the checkout snapshot stays.
  def order_checkout_supported?(%{metadata: %{"payment_option_type" => "online"}}), do: false

  def order_checkout_supported?(_order), do: true

  @doc """
  Whether the order was placed with an online payment option. Uses its
  checkout snapshot; older orders fall back to the live payment option.
  """
  @spec online?(map()) :: boolean()
  def online?(%{metadata: %{"payment_option_type" => type}}) when type in ~w(online offline),
    do: type == "online"

  def online?(%{payment_option_uuid: uuid}) when is_binary(uuid) do
    match?(%{type: "online"}, Billing.get_payment_option(uuid))
  rescue
    _ -> false
  end

  def online?(_order), do: false

  @doc "Whether this checkout requires a supported online payment, regardless of its status."
  @spec required?(map()) :: boolean()
  def required?(order) do
    payment_due?(Map.get(order, :total), Map.get(order, :line_items)) and supported?() and
      online?(order)
  end

  @doc """
  Whether `total` with these `lines` (of an order or a cart) is to be paid at
  checkout at all.
  """
  @spec payment_due?(Decimal.t() | nil, list() | nil) :: boolean()
  def payment_due?(total, lines), do: payable_total?(total) and not quoted?(lines)

  @doc "Whether the order is an online order that has not been paid yet."
  @spec awaiting?(map()) :: boolean()
  def awaiting?(%{status: status} = order) when status in @unpaid, do: required?(order)

  def awaiting?(_order), do: false

  # A price-on-request line counts 0 in the total, so a payment now would settle
  # the priced lines only and make the order `paid`, which billing no longer lets
  # anyone edit: the quoted amount could never be added. Such an order is placed
  # unpaid, and the shop agrees the price and collects the whole amount itself.
  defp quoted?(lines), do: PriceDisplay.any_line_on_request?(lines)

  # A free order (a full discount) has nothing to pay: a provider refuses a
  # zero session, which would strand the order on "Awaiting payment".
  defp payable_total?(%Decimal{} = total), do: Decimal.compare(total, 0) == :gt
  defp payable_total?(_total), do: true

  @doc """
  Starts the payment of `order` and returns where to send the shopper.

  `assigns` is the page's (it carries the locale the return URLs are built
  in); `origin:` is the scheme and host the shopper is on, so the provider
  sends them back to the host that holds their shop session cookie (the
  configured site URL when omitted). Returns `{:ok, url}`, `:paid` when billing
  says the order is already paid, or `{:error, reason}` with an atom
  `Errors.message/1` knows:

  - `:payment_unavailable` - the provider is not configured
  - `:payment_not_possible` - the order's option cannot be paid online (gone,
    made an offline one, or a provider that cannot take it), or the provider
    does not take the order's currency
  - `:payment_under_review` - billing holds an earlier payment of this order
    for an admin to check; paying again could charge the buyer twice
  - `:payment_start_failed` - anything else, worth another try
  """
  @spec start(map(), map(), keyword()) :: {:ok, String.t()} | :paid | {:error, atom()}
  def start(order, assigns, opts \\ []) do
    origin = opts[:origin] || Routes.base_url()

    opts =
      [
        success_url: return_url(origin, assigns, order, "success"),
        cancel_url: return_url(origin, assigns, order, "cancelled")
      ] ++ email_opt(order)

    # What the pages refuse is not asked of billing. A billing with
    # `hosted_checkout?/1` would refuse it too, before issuing an invoice.
    # The refusal is `:payment_not_possible`, not `:payment_unavailable`: no
    # wait makes the option payable, and the message says to contact the shop
    # rather than to try again.
    result =
      if order_checkout_supported?(order),
        do: billing_module().start_order_payment(order, opts),
        else: {:error, :payment_not_possible}

    start_result(result, order)
  rescue
    error -> failed(order, error)
  end

  defp start_result({:ok, %{url: url}}, _order) when is_binary(url), do: {:ok, url}
  defp start_result({:error, :already_paid}, _order), do: :paid

  defp start_result({:error, reason}, _order)
       when reason in [:provider_not_available, :not_configured],
       do: {:error, :payment_unavailable}

  defp start_result({:error, reason}, _order)
       when reason in [:currency_not_supported, :payment_not_possible],
       do: {:error, :payment_not_possible}

  defp start_result({:error, :payment_under_review}, _order),
    do: {:error, :payment_under_review}

  defp start_result({:error, reason}, order), do: failed(order, reason)
  defp start_result(other, order), do: failed(order, other)

  defp failed(order, reason) do
    Logger.warning(
      "[Shop] could not start the online payment of order #{order.order_number}: " <>
        inspect(reason)
    )

    {:error, :payment_start_failed}
  end

  # The shopper returns to the order page either way; the page decides what
  # to say from the order, so `payment=` is only a hint for the first render.
  defp return_url(origin, assigns, order, outcome) do
    origin <>
      Helpers.page_path(assigns, "/checkout/complete/#{order.uuid}", payment: outcome)
  end

  defp email_opt(%{billing_snapshot: %{"email" => email}}) when is_binary(email) and email != "",
    do: [customer_email: email]

  defp email_opt(_order), do: []

  defp billing_module,
    do: Application.get_env(:phoenix_kit_ecommerce, :online_payment_module, PhoenixKitBilling)

  defp providers_module,
    do:
      Application.get_env(
        :phoenix_kit_ecommerce,
        :billing_providers_module,
        PhoenixKitBilling.Providers
      )
end
