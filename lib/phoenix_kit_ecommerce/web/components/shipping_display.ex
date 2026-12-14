defmodule PhoenixKitEcommerce.Web.Components.ShippingDisplay do
  @moduledoc """
  What a carrier quote looks like to the buyer, shared by the destination
  picker, the checkout review and the order pages: the delivery time, the
  cash-on-delivery fee, the "estimated price" note and the friendly reason a
  method cannot serve a cart; and on the order pages, the order's shipments.

  The functions take plain values (a `Quote` eta with atom keys or the string
  keyed map an order keeps), so the same lines render for a live cart and for
  a stored order.

  `method_price/1` is the price cell of a method in the lists of the cart
  page and the checkout, estimates included (`Web.ShippingEstimates`).
  """

  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  import PhoenixKitEcommerce.Web.Helpers, only: [format_price: 2]
  import PhoenixKitWeb.Components.Core.Icon

  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitEcommerce.Shipments
  alias PhoenixKitEcommerce.Shipping.Codec
  alias PhoenixKitEcommerce.Web.StatusLabels

  @doc """
  Whether a quote status (`PhoenixKitEcommerce.shipping_quote_snapshot/2`)
  leaves a method without a price of its own: it needs a destination, or
  its quote is missing or stale. Such a row may show an estimate.
  """
  defguard is_unpriced_status(status) when status in [:needs_destination, :missing, :stale]

  attr :id, :string, required: true, doc: "prefix of the ids of the lines"
  attr :eta, :any, default: nil
  attr :cod_fee, :any, default: nil, doc: "Decimal or numeric string"
  attr :currency, :any, default: nil, doc: "currency struct or code of the fee"
  attr :fallback, :boolean, default: false

  @doc """
  The delivery time, the cash-on-delivery fee and the fallback note, each on
  its own line with the id `<id>-eta`, `<id>-cod-fee` and `<id>-fallback`.
  A line without data is not rendered.
  """
  def quote_details(assigns) do
    assigns =
      assigns
      |> assign(:eta_text, eta_text(assigns.eta))
      |> assign(:cod_fee_shown, positive_amount?(assigns.cod_fee))

    ~H"""
    <p :if={@eta_text} id={"#{@id}-eta"} class="flex items-center gap-1.5 text-sm">
      <.icon name="hero-clock" class="w-4 h-4 shrink-0 text-base-content/60" />
      <span>{@eta_text}</span>
    </p>
    <p
      :if={@cod_fee_shown}
      id={"#{@id}-cod-fee"}
      class="flex items-start gap-1.5 text-sm text-base-content/70"
    >
      <.icon name="hero-banknotes" class="w-4 h-4 mt-0.5 shrink-0" />
      <span>
        {gettext("Cash-on-delivery fee %{fee}, paid by the recipient to the carrier",
          fee: format_price(@cod_fee, @currency)
        )}
      </span>
    </p>
    <p
      :if={@fallback}
      id={"#{@id}-fallback"}
      class="flex items-start gap-1.5 text-sm text-base-content/70"
    >
      <.icon name="hero-information-circle" class="w-4 h-4 mt-0.5 shrink-0 text-warning" />
      <span>{gettext("Estimated price: the carrier did not respond")}</span>
    </p>
    """
  end

  attr :id, :string, required: true, doc: "id of the cell; each state gets `<id>-<state>`"
  attr :class, :any, default: nil
  attr :presented, :map, required: true, doc: "`PhoenixKitEcommerce.present_shipping_method/2`"

  attr :estimate, :any,
    default: nil,
    doc:
      "the row of `Web.ShippingEstimates` (`:loading`, `{:ok, presented}`, `:unavailable`, `:none`) or `nil`"

  attr :currency, :any, required: true, doc: "currency struct or code of the cart"

  @doc """
  The price cell of a method in a page's list of shipping methods. A
  calculated method without its own current quote shows its estimate when
  there is one (`<id>-estimate`, like a price), a skeleton while it is asked
  (`<id>-loading`), "Not available" for a carrier's business error, and
  "Calculated for your address" otherwise (`<id>-calculated`). The other
  states: `<id>-pay-on-delivery`, `<id>-free`, `<id>-unavailable`,
  `<id>-amount`. Which one is `price_state/2`. The cell is `aria-busy` while
  it is asked. An amount never wraps; the badges may, on a narrow screen.
  """
  def method_price(assigns) do
    state = price_state(assigns.presented, assigns.estimate)
    assigns = assigns |> assign(:state, state) |> assign(:busy?, state == :loading)

    ~H"""
    <div id={@id} class={@class} aria-busy={@busy? && "true"}>
      <%= case @state do %>
        <% :pay_on_delivery -> %>
          <span
            id={"#{@id}-pay-on-delivery"}
            class="badge badge-info badge-soft h-auto min-h-6 py-0.5 text-center leading-tight"
          >
            {gettext("Paid on delivery")}
          </span>
        <% :free -> %>
          <span id={"#{@id}-free"} class="badge badge-success">{gettext("FREE")}</span>
        <% {:estimate, price} -> %>
          <span id={"#{@id}-estimate"} class="font-semibold whitespace-nowrap">
            {format_price(price, @currency)}
          </span>
        <% :loading -> %>
          <span id={"#{@id}-loading"} class="skeleton inline-block h-4 w-16 align-middle">
            <span class="sr-only">{gettext("Calculating the delivery price...")}</span>
          </span>
        <% :unavailable -> %>
          <span
            id={"#{@id}-unavailable"}
            class="badge badge-error badge-soft h-auto min-h-6 py-0.5 text-center leading-tight"
          >
            {gettext("Not available")}
          </span>
        <% :calculated -> %>
          <span id={"#{@id}-calculated"} class="text-sm font-normal text-base-content/60">
            {gettext("Calculated for your address")}
          </span>
        <% {:amount, price} -> %>
          <span id={"#{@id}-amount"} class="font-semibold whitespace-nowrap">
            {format_price(price, @currency)}
          </span>
      <% end %>
    </div>
    """
  end

  @doc """
  What the price cell of a listed method shows, the one decision behind
  `method_price/1` and the comparison list (`Web.ShippingComparison`), which
  sorts, badges and summarises by it:

    * `:pay_on_delivery`, `:free`
    * for a calculated method without its own current quote (`quote_status`
      `:needs_destination`, `:missing`, `:stale`): `{:estimate, price}`,
      `:loading` (asked), `:unavailable` (a carrier's business error) or
      `:calculated` (nothing to show)
    * `:unavailable` for a method that cannot serve the cart
    * `{:amount, price}` otherwise (`price` may be `nil`)
  """
  @spec price_state(map(), term()) ::
          :pay_on_delivery
          | :free
          | {:estimate, term()}
          | :loading
          | :unavailable
          | :calculated
          | {:amount, term()}
  def price_state(%{pay_on_delivery?: true}, _estimate), do: :pay_on_delivery
  def price_state(%{free?: true}, _estimate), do: :free

  def price_state(%{quote_status: status}, estimate) when is_unpriced_status(status) do
    case estimate do
      {:ok, estimate} -> {:estimate, estimate.price}
      :loading -> :loading
      :unavailable -> :unavailable
      _none -> :calculated
    end
  end

  def price_state(%{quote_status: :unavailable}, _estimate), do: :unavailable
  def price_state(presented, _estimate), do: {:amount, presented.price}

  attr :item, :map, required: true, doc: "the shipping line of the order"
  attr :metadata, :map, required: true, doc: "the metadata of the order"

  @doc """
  What an order remembers of a carrier-priced shipping line: where it goes
  (`id="order-shipping-destination"`) and the lines of `quote_details/1` with
  the prefix `order-shipping`. Nothing for an ordinary method's line.
  """
  def order_shipping_details(assigns) do
    entry = Codec.get(assigns.metadata, :shipping_quote)
    stored = Codec.get(entry, :quote)

    assigns =
      assigns
      |> assign(:label, assigns.item["destination_label"])
      |> assign(:eta, assigns.item["eta"])
      |> assign(:cod_fee, Codec.get(stored, :cod_fee))
      |> assign(:currency, Codec.get(stored, :currency))
      |> assign(:fallback, Codec.get(entry, :status) == "fallback")

    ~H"""
    <div
      :if={@label || eta_text(@eta) || @fallback || positive_amount?(@cod_fee)}
      id="order-shipping-details"
      class="mt-1 space-y-1 text-base-content/70"
    >
      <p :if={@label} id="order-shipping-destination" class="flex items-start gap-1.5 text-sm">
        <.icon name="hero-map-pin" class="w-4 h-4 mt-0.5 shrink-0" />
        <span class="break-words">{@label}</span>
      </p>
      <.quote_details
        id="order-shipping"
        eta={@eta}
        cod_fee={@cod_fee}
        currency={@currency}
        fallback={@fallback}
      />
    </div>
    """
  end

  attr :shipments, :list,
    required: true,
    doc: "the order's shipments the buyer is shown, newest first (`Shipments.buyer_shipments/1`)"

  @doc """
  The order's shipments for the buyer, one block each (`id="order-shipment-<uuid>"`):
  the carrier, the status, the tracking number and the tracking link, which is
  rendered only when it is a web address (`Shipments.web_url/1`). Nothing
  without a shipment.
  """
  def order_shipments(assigns) do
    ~H"""
    <div :if={@shipments != []} id="order-shipments" class="space-y-3">
      <div
        :for={shipment <- @shipments}
        id={"order-shipment-#{shipment.uuid}"}
        class="flex items-start gap-3 text-sm"
      >
        <.icon name="hero-truck" class="w-5 h-5 mt-0.5 shrink-0 text-base-content/60" />
        <div class="min-w-0 space-y-0.5">
          <div class="flex flex-wrap items-center gap-2">
            <span class="font-medium">{Shipments.carrier_name(shipment)}</span>
            <span class="badge badge-ghost badge-sm">{StatusLabels.shipment(shipment.status)}</span>
          </div>
          <div :if={tracking_number?(shipment)} class="text-base-content/70">
            {gettext("Tracking number")}:
            <span class="font-mono break-all">{shipment.tracking_number}</span>
          </div>
          <.tracking_link shipment={shipment} />
        </div>
      </div>
    </div>
    """
  end

  # A carrier's result is stored as it comes, so a blank number is possible;
  # it must not render the label with nothing after it.
  defp tracking_number?(%{tracking_number: number}) when is_binary(number),
    do: String.trim(number) != ""

  defp tracking_number?(_shipment), do: false

  attr :shipment, :map, required: true

  defp tracking_link(assigns) do
    assigns = assign(assigns, :url, Shipments.web_url(assigns.shipment.tracking_url))

    ~H"""
    <a
      :if={@url}
      id={"order-shipment-#{@shipment.uuid}-tracking"}
      href={@url}
      target="_blank"
      rel="noopener noreferrer"
      class="link link-primary inline-flex items-center gap-1"
    >
      {gettext("Track your parcel")}
      <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4" />
    </a>
    """
  end

  @doc """
  The delivery time as a sentence that promises no more than it knows
  (`eta_bounds/1`): a date ("by 12.10.2026"); both bounds, a range of days
  or a number of days; only the upper bound, "up to" that many days (0: the
  same day); only a lower bound, at least that many days. `nil` when the
  carrier or the method gave none.
  """
  @spec eta_text(term()) :: String.t() | nil
  def eta_text(eta) do
    case eta_bounds(eta) do
      {:date, date} ->
        gettext("Delivery by %{date}", date: UtilsDate.format_date_with_user_format(date))

      {:days, nil, 0} ->
        gettext("Same-day delivery")

      {:days, nil, max} ->
        up_to_days(max)

      {:days, min, nil} ->
        at_least_days(min)

      {:days, days, days} ->
        days_count(days)

      {:days, min, max} ->
        days_range(min, max)

      nil ->
        nil
    end
  end

  @doc """
  What a delivery time (a `Quote` eta with atom keys, or the string keyed
  map an order keeps) says: `{:date, date}`, `{:days, min, max}` with at
  least one bound, or `nil`. A carrier's answer is not trusted: a negative
  bound is no bound, swapped bounds are put in order, and a lower bound of 0
  promises nothing (`{:days, nil, max}`, and alone `nil`).
  """
  @spec eta_bounds(term()) ::
          {:date, Date.t()}
          | {:days, pos_integer() | nil, non_neg_integer() | nil}
          | nil
  def eta_bounds(eta) when is_map(eta) do
    date = eta |> Codec.get(:date) |> Codec.date()
    bounds = Enum.map([:min_days, :max_days], &(eta |> Codec.get(&1) |> days()))

    case {date, bounds} do
      {%Date{}, _bounds} ->
        {:date, date}

      {nil, [first, second]} when is_integer(first) and is_integer(second) ->
        days_bounds(min(first, second), max(first, second))

      {nil, [low, high]} ->
        days_bounds(low, high)
    end
  end

  def eta_bounds(_other), do: nil

  defp days(value) do
    case Codec.integer(value) do
      days when is_integer(days) and days >= 0 -> days
      _none_or_negative -> nil
    end
  end

  defp days_bounds(low, high) when low in [0, nil] and is_nil(high), do: nil
  defp days_bounds(0, high), do: {:days, nil, high}
  defp days_bounds(low, high), do: {:days, low, high}

  defp days_range(min, max) do
    ngettext("Delivery in %{min}–%{max} day", "Delivery in %{min}–%{max} days", max,
      min: min,
      max: max
    )
  end

  defp days_count(days) do
    ngettext("Delivery in %{count} day", "Delivery in %{count} days", days)
  end

  defp up_to_days(days) do
    ngettext("Delivery in up to %{count} day", "Delivery in up to %{count} days", days)
  end

  defp at_least_days(days) do
    ngettext("Delivery in at least %{count} day", "Delivery in at least %{count} days", days)
  end

  @doc """
  The reason (`CartQuote.error_reason/1` form) a method cannot serve a cart,
  in words the buyer understands.
  """
  @spec unavailable_text(term()) :: String.t()
  def unavailable_text("too_heavy"),
    do: gettext("This delivery method is not available: the order is too heavy for it.")

  def unavailable_text("too_large"),
    do: gettext("This delivery method is not available: the order is too large for it.")

  def unavailable_text("service_unavailable"),
    do: gettext("This delivery service is not available right now.")

  def unavailable_text("unsupported_destination"),
    do: gettext("This delivery method does not deliver to the chosen place.")

  def unavailable_text(_other),
    do: gettext("This delivery method is not available for this order.")

  @doc "Whether `amount` (Decimal, number or numeric string) is greater than zero."
  @spec positive_amount?(term()) :: boolean()
  def positive_amount?(amount) do
    case Codec.decimal(amount) do
      %Decimal{} = decimal -> Decimal.compare(decimal, 0) == :gt
      nil -> false
    end
  end
end
