defmodule PhoenixKitEcommerce.Shipping.Provider do
  @moduledoc """
  Contract for a shipping provider (a carrier adapter or a built-in price rule).

  A provider is a plain module. It is registered in the host config and then
  shows up in the shipping method admin form:

      config :phoenix_kit_ecommerce,
        shipping_providers: [MyShop.Shipping.MyCarrier]

  Call the providers through `PhoenixKitEcommerce.Shipping` rather than
  directly: the facade adds caching, a timeout, telemetry and turns
  exceptions into `{:error, {:provider_crashed, message}}`.

  ## Required callbacks

    * `key/0` - unique, stable identifier stored on shipping methods
    * `label/0` - human readable name
    * `services/1` - the `PhoenixKitEcommerce.Shipping.Service` list. It takes
      the context because the answer may depend on credentials: a carrier
      without an API key might only support manual pickup point entry
      (`lookup: :manual`). The shop owner ticks which of the services a
      shipping method offers and the shopper chooses among those at checkout,
      so `quote/2` and the lookups must work for every service listed
      (`RateRequest.service` and `Context.service` name the one chosen)
    * `settings_fields/0` - `PhoenixKitEcommerce.Shipping.Field` list for the
      admin form; values arrive in `ctx.settings` with string keys
    * `quote/2` - price a `PhoenixKitEcommerce.Shipping.RateRequest`

  ## Optional callbacks

    * `search_localities/2` - autocomplete over cities for the query string
    * `list_pickup_points/4` - `(locality, service_key, query, ctx)`; the
      query narrows the list (a big city can have thousands of points), `nil`
      means no narrowing. A provider that lists the points around a locality
      with none of its own can set each one's `PickupPoint.distance_m` (metres
      in a straight line). The checkout picker and the shipment's destination
      editor show it, nothing stores it; a negative value, or one over
      20 100 km (farther than any two places on Earth), is not shown
    * `validate_destination/3` - extra checks of what the customer entered.
      `:ok`, or `{:error, message}` with an explanation for the customer
      (called through `PhoenixKitEcommerce.Shipping.validate_destination/3`)
    * `integration/0` - describes the provider for PhoenixKit Integrations:
      a map with `key`, `name`, `auth_type: :api_key`, `setup_fields` and
      `capabilities: [:shipping]`. The secret field must be called `api_key`
      or core will not encrypt it. When present, the facade loads the
      connection and passes it as `ctx.credentials` (`nil` if there is none)
      and its uuid as `ctx.integration_uuid`. A setup field called
      `environment` (`"sandbox"`, `"production"`...) is recorded with every
      shipment, and a shipment is not touched through a connection whose
      environment has changed since

    * `currencies/0` - ISO 4217 codes the provider prices in. When exported,
      `Shipping.quote/2` answers `{:error, :unsupported_currency}` for any
      other `RateRequest.currency` without calling the provider

    * `countries/0` - ISO 3166-1 alpha-2 codes of the destination countries the
      provider delivers to. Absent or `[]` means any. When the context (or the
      request) names another country, the `Shipping` facade answers
      `{:error, :unsupported_destination}` without calling the provider, and
      the shop shows the method as unavailable. A `Service` narrows this
      further with `Service.countries`. `Shipping.providers_for_country/1`
      lists the providers that serve a country

  ### After the order

  A provider that can register shipments with the carrier exports
  `create_shipment/2`; the shop offers its paid orders for shipping only
  then. The other three are optional on their own. Call them through the
  facade (`Shipping.create_shipment/2`, `cancel_shipment/2`, `print_labels/3`,
  `track/2`): the same isolation and telemetry as `quote/2`, never cached.

    * `create_shipment/2` - register a `PhoenixKitEcommerce.Shipping.ShipmentRequest`;
      `{:ok, ShipmentResult.t()}` with a `carrier_ref` or a `tracking_number`.
      The facade waits `ctx.opts[:timeout]`, 30 seconds by default
    * `cancel_shipment/2` - cancel a `ShipmentRef` at the carrier; `:ok`
    * `print_labels/3` - the labels of several `ShipmentRef`s of this
      provider as one document, laid out by `LabelOptions`:
      `{:ok, %{content_type: "application/pdf", body: binary}}`. Where the
      carrier hands out a URL, the adapter downloads it itself (from that
      carrier's hosts only) and returns the whole document
    * `track/2` - the current state of several `ShipmentRef`s, all of one
      connection: `{:ok, [TrackingUpdate.t()]}`, updates for the refs that
      have news. A ref the answer leaves out has none: silence means no
      change (a carrier that lists only what changed since a time answers
      that way), so an adapter does not repeat a state it has nothing new
      about, and returns an error rather than a short answer when it could
      not ask. The shop passes the whole group in one call, at most 1000
      refs; splitting them into carrier calls (a page size, one call per run)
      is the adapter's job. The facade waits `ctx.opts[:timeout]`, 60
      seconds by default, for the whole call

  **The errors of `create_shipment/2` decide what the shop does next**, so
  they must be honest about whether the carrier may have the shipment:

    * `{:error, {:rejected, message}}` - the carrier certainly does not have
      it: the adapter's own checks refused the request before sending it, or
      the carrier answered HTTP 400, 401, 403, 404, 422 or 429. The shop
      marks the attempt failed and lets the admin correct and retry it.
      `message` is shown to the admin and stored (masked)
    * `{:error, {:http_status, status}}` or `{:http_status, status, detail}` -
      the HTTP answer as it is; the shop applies the same rule to `status`
    * `{:error, :econnrefused}` (or a transport error whose `reason` is
      `:econnrefused`) - nothing was sent; also a definite failure
    * anything else - a timeout, a crash, HTTP 408, 409 or 5xx, a transport
      error after sending, an answer that cannot be read - leaves the shop
      unsure: the shipment is marked unknown and the admin checks the
      carrier's portal. It is never retried automatically

  The adapter never retries `create_shipment/2` itself: a repeat of a call
  whose outcome it does not know may register a second shipment. It sends
  `ShipmentRequest.idempotency_key` where the carrier's API takes one, and
  otherwise answers with what it knows; the admin decides the rest.

  `Shipping.definite_failure?/1` applies this rule. Error reasons are logged
  by their shape only; the message itself is stored masked on the shipment.

  ## Rules for adapters

    * **Pure `services/1` and `validate_destination/3`.** No network, no
      database, no file access: only the context and the arguments. Core calls
      them from render paths, under the cart row lock and with a 2 second
      timeout; anything slow belongs in `quote/2` or the lookups. They get a
      context without credentials where core does not need them.

    * **Settings.** `RateRequest.origin` is filled by core from `ctx.settings`
      (the provider settings of the method), which stays the single source of
      truth; adapters read `ctx.settings`.
    * **Country.** `ctx.country` and `RateRequest.country` are the destination
      country; they are `nil` while the shopper has not given one, and then
      nothing is refused. `search_localities/2` and `list_pickup_points/4`
      should search that country only, and a provider that serves several sets
      `Locality.country`. A restriction of the carrier that depends on the
      country (no cash on delivery to Poland, say) is a business error:
      `{:error, :unsupported_destination}` or `{:error, :service_unavailable}`.
    * **Money.** `RateRequest.declared_value` and `cod_amount` are in
      `RateRequest.currency`; `Quote.amount` must be a non-negative `Decimal`
      or the answer is rejected as `{:bad_return, _}`.
    * **Credentials.** Work with `ctx.credentials == nil` whenever the carrier
      allows it (a keyless mode). Error reasons must never contain secrets:
      they are logged and may be stored.
    * **Manual pickup points.** For `lookup: :manual` the UI builds the point
      with `PhoenixKitEcommerce.Shipping.PickupPoint.manual/1`; read
      `pickup_point.id` (the code the customer typed).
    * **`extra` maps** of localities, points and addresses are provider-private;
      their values are strings once a JSON round-trip has happened (carts and
      orders), so keep references as strings.

  ## Estimates (`Service.rate_scope`)

  The list of methods at checkout shows a price on a row before the shopper
  has given that method a place to deliver to, when the service of the row
  declares that its price does not depend on that place:

    * `rate_scope: :country` - `quote/2` answers a request whose destination
      is empty (no locality, no pickup point, no address; `RateRequest.country`
      names the country), and the amount it answers is the amount it answers
      for ANY valid destination in that country
    * `rate_scope: :locality` - `quote/2` answers a request whose destination
      holds only a locality of this provider (no pickup point, no address),
      and the amount is the amount for ANY pickup point or address within it

  Parcels, declared value, cash-on-delivery amount and currency are the same
  as in the request for the place the shopper picks later. A service that
  declares no scope (`:destination`, the default) is never asked for an
  estimate. An estimate is only displayed: the shopper is charged the quote
  for the place they pick, and the shop reports an estimate that differed
  from it (`[:phoenix_kit_ecommerce, :shipping, :estimate_mismatch]`, see
  `PhoenixKitEcommerce.Shipping`) as a provider that broke this promise. A
  price that depends on the pickup point (a surcharge by point or by
  address) must keep the default scope.

  An estimate answered with `:too_heavy`, `:too_large`,
  `:service_unavailable`, `:unsupported_destination` or
  `:unsupported_currency` shows the method as unavailable: those depend on
  what the estimate shares with the real request (parcels, country, cash on
  delivery, currency). `:invalid_destination` and `:no_rates` show no price,
  like any other error: answered to a destination left partial on purpose,
  they may only mean it was not enough. Estimates have a per-provider rate
  limit of their own, apart from the lookups' (see
  `PhoenixKitEcommerce.Shipping.RateLimit`); `:rate_limited` shows no price
  either, and the page asks again a few times.

  ## Errors

  Return `{:error, reason}`. These reasons are *business errors*:
  `:too_heavy`, `:too_large`, `:service_unavailable`, `:unsupported_destination`,
  `:invalid_destination`, `:unsupported_currency`, `:no_rates` (also as
  `{reason, details}`). They mean "this method cannot serve this cart", and
  the shop shows the method as unavailable. The exception is
  `:invalid_destination` from `quote/2` for a service that takes a pickup
  point or an address: the shopper is asked for another one (the cart's
  status is `:needs_destination`, reason `"invalid_destination"`; the public
  cart API reports the same `quote_status`). Every other reason (timeout,
  crash, transport, HTTP, provider-specific tuples) is transient: the shop
  falls back to the price of the method and the facade caches the failure
  briefly. `PhoenixKitEcommerce.Shipping.business_error?/1` makes the
  distinction.

  ## Example

      defmodule MyShop.Shipping.MyCarrier do
        @behaviour PhoenixKitEcommerce.Shipping.Provider

        alias PhoenixKitEcommerce.Shipping.{Context, Quote, RateRequest, Service}

        @impl true
        def key, do: "my_carrier"

        @impl true
        def label, do: "My carrier"

        @impl true
        def services(%Context{}) do
          [%Service{key: "home", label: "Courier", destination: :address}]
        end

        @impl true
        def settings_fields, do: []

        @impl true
        def quote(%RateRequest{parcels: parcels}, %Context{currency: currency}) do
          grams = parcels |> Enum.map(& &1.weight_g) |> Enum.sum()

          {:ok,
           %Quote{
             amount: Decimal.new(50 + div(grams, 1000) * 10),
             currency: currency,
             source: :api
           }}
        end
      end
  """

  alias PhoenixKitEcommerce.Shipping.{
    Context,
    Destination,
    Field,
    LabelOptions,
    Locality,
    PickupPoint,
    Quote,
    RateRequest,
    Service,
    ShipmentRef,
    ShipmentRequest,
    ShipmentResult,
    TrackingUpdate
  }

  @callback key() :: String.t()
  @callback label() :: String.t()
  @callback services(Context.t()) :: [Service.t()]
  @callback settings_fields() :: [Field.t()]
  @callback quote(RateRequest.t(), Context.t()) :: {:ok, Quote.t()} | {:error, term()}
  @callback search_localities(String.t(), Context.t()) ::
              {:ok, [Locality.t()]} | {:error, term()}
  @callback list_pickup_points(Locality.t(), String.t(), String.t() | nil, Context.t()) ::
              {:ok, [PickupPoint.t()]} | {:error, term()}
  @callback validate_destination(Destination.t(), Service.t(), Context.t()) ::
              :ok | {:error, String.t()}
  @callback integration() :: map() | nil
  @callback currencies() :: [String.t()]
  @callback countries() :: [String.t()]

  @callback create_shipment(ShipmentRequest.t(), Context.t()) ::
              {:ok, ShipmentResult.t()} | {:error, term()}
  @callback cancel_shipment(ShipmentRef.t(), Context.t()) :: :ok | {:error, term()}
  @callback print_labels([ShipmentRef.t()], LabelOptions.t(), Context.t()) ::
              {:ok, %{content_type: String.t(), body: binary()}} | {:error, term()}
  @callback track([ShipmentRef.t()], Context.t()) ::
              {:ok, [TrackingUpdate.t()]} | {:error, term()}

  @optional_callbacks search_localities: 2,
                      list_pickup_points: 4,
                      validate_destination: 3,
                      integration: 0,
                      currencies: 0,
                      countries: 0,
                      create_shipment: 2,
                      cancel_shipment: 2,
                      print_labels: 3,
                      track: 2
end
