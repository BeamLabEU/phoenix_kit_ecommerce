defmodule PhoenixKitEcommerce.Web.ShippingCity do
  @moduledoc """
  The city of the order on the pages that list the shipping methods (the
  checkout's shipping step and the cart page): the "Deliver to" field above
  the list, and the city every method's destination picker looks up.

  The field edits `PhoenixKitEcommerce.set_cart_shipping_city/2`. Nothing is
  sent while the shopper types: the debounced `phx-change`
  (`"deliver_to_change"`) only checks the text and keeps it; Enter (the
  form's submit) and leaving the field (`phx-blur`) send `"deliver_to"`,
  which stores it. No provider is asked by the field: the selected method's
  picker looks the new city up, as it does a billing city (see
  `PhoenixKitEcommerce.Shipping.DestinationSuggestion.with_city/2`).

  It shows the city of the order the shopper named, else the city of the
  place on the cart (not one known to be in another country), else the
  billing city (the checkout's suggestion), and
  the cart's country beside it. A text equal to what the field shows stores
  nothing, so tabbing through the field does not turn the billing city into
  the shopper's own.

  The field is rendered only when a listed method's service asks for a place
  in a city (a pickup point or an address, found by search or typed in): the
  selected method's service comes from the page's snapshot, every other
  method's default from `PhoenixKitEcommerce.shipping_service_in_effect/2`,
  remembered per method, country and service (a lookup that fails counts as
  no city for 30 s, then is asked again). A lookup that timed out is also
  remembered on the node for the provider and country, by the service lookup
  of the list features the estimates use too
  (`PhoenixKitEcommerce.shipping_estimate_requests/3`): a hanging provider
  costs the field, the groups and the estimates together one timeout per
  30 s. The cart's own quote and the checkout gate never read that memo.
  What each service delivers to is kept as `kinds` (`:pickup_point`,
  `:address`, `:none`, or `:unknown` while a lookup fails), which
  `Web.ShippingComparison` groups the list by.

  Assigns `:shipping_city`: `%{shown?, value, draft, error, country,
  country_name, suggestion, memo, dropped, kinds}`; `suggestion` is what the
  pages pass to the picker.
  """

  use PhoenixKitEcommerce.Web, :html

  import PhoenixKitWeb.Components.Core.Icon
  import PhoenixKitWeb.Components.Core.Input

  alias Phoenix.LiveView.Socket
  alias PhoenixKit.Utils.CountryData
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipping.{CartQuote, Destination, DestinationSuggestion, Locality}
  alias PhoenixKitEcommerce.Shipping.Service

  @debounce 400
  # A service lookup that failed is asked again after this long.
  @retry_ms 30_000

  @doc """
  Works the field and the picker's suggestion out for the page's `:cart`:
  `methods` are the methods the page lists (`[]` when it lists none),
  `snapshot` the cart's `PhoenixKitEcommerce.shipping_quote_snapshot/2`,
  `billing` the checkout's billing suggestion (`nil` on the cart page).
  """
  @spec assign_city(Socket.t(), [map()], map() | nil, DestinationSuggestion.t() | nil) ::
          Socket.t()
  def assign_city(socket, methods, snapshot, billing) do
    cart = socket.assigns.cart
    previous = Map.get(socket.assigns, :shipping_city) || %{}
    explicit = Shop.cart_shipping_city(cart)
    value = explicit || place_city(cart) || (billing && billing.city) || ""
    {kinds, memo} = method_kinds(cart, methods, snapshot, Map.get(previous, :memo, %{}))

    # What the shopper was typing stays, unless the city it was typed over
    # changed meanwhile (a city picked in a picker, another tab): then it is
    # dropped, and the same text arriving late (a debounced change, the blur
    # of the input that still holds it) is ignored until something else is
    # typed.
    {draft, error, dropped} =
      if Map.get(previous, :value) == value,
        do: {Map.get(previous, :draft), Map.get(previous, :error), Map.get(previous, :dropped)},
        else: {nil, nil, Map.get(previous, :draft) || Map.get(previous, :dropped)}

    assign(socket, :shipping_city, %{
      shown?: Enum.any?(kinds, fn {_uuid, kind} -> kind in [:pickup_point, :address] end),
      value: value,
      draft: draft,
      error: error,
      country: cart.shipping_country,
      country_name: CountryData.country_name(cart.shipping_country),
      suggestion: DestinationSuggestion.with_city(billing, explicit),
      memo: memo,
      dropped: dropped,
      kinds: kinds
    })
  end

  @doc """
  Takes the field's `phx-change`: the text is checked and kept as typed,
  nothing is stored. A payload without a text, or a field that is not shown,
  changes nothing.
  """
  @spec change(Socket.t(), map()) :: Socket.t()
  def change(socket, params) do
    field = socket.assigns.shipping_city

    case text(params) do
      text when is_binary(text) and field.shown? and text != field.dropped ->
        error = if CartQuote.clean_city(text) == :error, do: invalid_message()
        draft = if is_nil(error) and String.trim(text) == field.value, do: nil, else: cap(text)
        update_field(socket, draft: draft, error: error, dropped: nil)

      _unreadable_hidden_or_stale ->
        socket
    end
  end

  @doc """
  Takes the field's submit or blur: stores the city when it differs from what
  the field shows. `{:ok, cart, socket}` after a write, `{:noop, socket}` when
  there was nothing to store (or nothing readable, or no field shown),
  `{:error, socket}` with the message in the field.
  """
  @spec commit(Socket.t(), map()) ::
          {:ok, map(), Socket.t()} | {:noop, Socket.t()} | {:error, Socket.t()}
  def commit(socket, params) do
    field = socket.assigns.shipping_city

    case text(params) do
      text when is_binary(text) and field.shown? and text != field.dropped ->
        store(update_field(socket, dropped: nil), field, text)

      _unreadable_hidden_or_stale ->
        {:noop, socket}
    end
  end

  defp store(socket, field, text) do
    if String.trim(text) == field.value do
      {:noop, update_field(socket, draft: nil, error: nil)}
    else
      case Shop.set_cart_shipping_city(socket.assigns.cart, text) do
        {:ok, cart} ->
          {:ok, cart, update_field(socket, draft: nil, error: nil)}

        {:error, :invalid_destination} ->
          {:error, update_field(socket, draft: cap(text), error: invalid_message())}

        # Another tab moved the cart to another country; this page has not
        # heard of it yet.
        {:error, :stale} ->
          message =
            gettext(
              "Your delivery details changed in another window. Please reload the page and choose again."
            )

          {:error, update_field(socket, draft: cap(text), error: message)}

        {:error, _reason} ->
          message = gettext("The city could not be saved. Please try again.")
          {:error, update_field(socket, draft: cap(text), error: message)}
      end
    end
  end

  defp update_field(socket, changes) do
    update(socket, :shipping_city, &Map.merge(&1, Map.new(changes)))
  end

  defp invalid_message,
    do:
      gettext("Please enter the name of a city (up to %{count} characters).",
        count: CartQuote.city_length()
      )

  # The text of the form (`"city"`) or of the blur (`"value"`); `nil` for a
  # payload that carries none.
  defp text(%{"city" => text}) when is_binary(text), do: text
  defp text(%{"value" => text}) when is_binary(text), do: text
  defp text(_params), do: nil

  # What is kept of a refused text to show it back: at most the bytes a city
  # may have, cut on a character boundary.
  defp cap(text) do
    if byte_size(text) <= CartQuote.city_bytes() do
      text
    else
      for <<char::utf8 <- binary_part(text, 0, CartQuote.city_bytes())>>,
        into: "",
        do: <<char::utf8>>
    end
  end

  # `{kinds, memo}`: what each listed method's service delivers to (a
  # pickup point or an address is in a city). The selected method's service
  # comes from the snapshot; any other method's is looked up once per method,
  # country and service, and a lookup that failed counts as `:unknown` for
  # `@retry_ms`, then is asked again.
  defp method_kinds(_cart, [], _snapshot, _memo), do: {%{}, %{}}

  defp method_kinds(cart, methods, snapshot, memo) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(methods, {%{}, %{}}, fn method, {kinds, kept} ->
      {kind, kept} = method_kind(cart, method, snapshot, memo, kept, now)
      {Map.put(kinds, method.uuid, kind), kept}
    end)
  end

  defp method_kind(
         cart,
         method,
         %{service: %Service{destination: destination}},
         _memo,
         kept,
         _now
       )
       when method.uuid == cart.shipping_method_uuid,
       do: {destination, kept}

  defp method_kind(cart, method, _snapshot, memo, kept, now) do
    key = memo_key(cart, method)

    case Map.fetch(memo, key) do
      {:ok, {:failed, at} = failed} when now - at < @retry_ms ->
        {:unknown, Map.put(kept, key, failed)}

      {:ok, kind} when is_atom(kind) ->
        {kind, Map.put(kept, key, kind)}

      _unknown_or_expired ->
        answer =
          case Shop.shipping_service_in_effect(cart, method) do
            {:ok, %Service{destination: destination}} -> destination
            {:ok, nil} -> :none
            {:error, _reason} -> {:failed, now}
          end

        {if(is_atom(answer), do: answer, else: :unknown), Map.put(kept, key, answer)}
    end
  end

  defp memo_key(cart, method) do
    service =
      if method.uuid == cart.shipping_method_uuid, do: Shop.cart_shipping_service_key(cart)

    {method.uuid, method.updated_at, cart.shipping_country, service}
  end

  # The city of the place on the cart, unless the place is known to be in
  # another country than the cart's (a country changed after it was picked).
  defp place_city(cart) do
    case Shop.cart_shipping_destination(cart) do
      %Destination{locality: %Locality{name: name, country: country}}
      when is_binary(name) and name != "" ->
        if is_nil(country) or is_nil(cart.shipping_country) or country == cart.shipping_country,
          do: name

      _none ->
        nil
    end
  end

  attr :id, :string, required: true, doc: "prefix of the ids of the field's parts"
  attr :city, :map, required: true, doc: "the `:shipping_city` assign"

  @doc """
  The "Deliver to" field: the city input (`<id>-input`) in a form
  (`<id>-form`), the cart's country beside it (`<id>-country`) and the
  message of a refused text (`<id>-error`).
  """
  def deliver_to(assigns) do
    assigns =
      assigns
      |> assign(:value, assigns.city.draft || assigns.city.value)
      |> assign(:debounce, @debounce)
      |> assign(:max, CartQuote.city_length())

    ~H"""
    <.form
      for={%{}}
      id={"#{@id}-form"}
      class="mb-5"
      phx-change="deliver_to_change"
      phx-submit="deliver_to"
    >
      <div class="flex items-end gap-2">
        <.input
          id={"#{@id}-input"}
          name="city"
          value={@value}
          label={gettext("Deliver to")}
          placeholder={gettext("Your city")}
          autocomplete="address-level2"
          maxlength={@max}
          wrapper_class="min-w-0 flex-1"
          class={@city.error && "input-error"}
          phx-debounce={@debounce}
          phx-blur="deliver_to"
          aria-invalid={@city.error && "true"}
          aria-describedby={describedby(@id, @city)}
        >
          <:icon><.icon name="hero-map-pin" class="h-[1em] w-[1em] opacity-50" /></:icon>
        </.input>
        <span
          :if={@city.country_name}
          id={"#{@id}-country"}
          class="inline-flex h-10 max-w-[45%] shrink-0 items-center gap-1.5 rounded-field bg-base-200 px-3 text-sm text-base-content/70"
          title={@city.country_name}
        >
          <.icon name="hero-globe-europe-africa" class="h-4 w-4 shrink-0" />
          <span class="truncate">{@city.country_name}</span>
        </span>
      </div>
      <p :if={@city.error} id={"#{@id}-error"} class="mt-1.5 text-sm text-error" role="alert">
        {@city.error}
      </p>
    </.form>
    """
  end

  defp describedby(id, city) do
    [city.country_name && "#{id}-country", city.error && "#{id}-error"]
    |> Enum.filter(& &1)
    |> case do
      [] -> nil
      ids -> Enum.join(ids, " ")
    end
  end
end
