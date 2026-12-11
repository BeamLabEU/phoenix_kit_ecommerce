defmodule PhoenixKitEcommerce.Web.ShippingCity do
  @moduledoc """
  The city of the order on the pages that list the shipping methods (the
  checkout's shipping step and the cart page): the "Deliver to" field above
  the list, and the city every method's destination picker looks up.

  The field edits `PhoenixKitEcommerce.set_cart_preferred_city/2`. Nothing is
  sent while the shopper types: the debounced `phx-change`
  (`"deliver_to_change"`) only checks the text and keeps it; Enter (the
  form's submit) and leaving the field (`phx-blur`) send `"deliver_to"`,
  which stores it. No provider is asked by the field: the selected method's
  picker looks the new city up, as it does a billing city (see
  `PhoenixKitEcommerce.Shipping.DestinationSuggestion.with_city/2`).

  It shows the city of the order the shopper named, else the city of the
  place on the cart, else the billing city (the checkout's suggestion), and
  the cart's country beside it. A text equal to what the field shows stores
  nothing, so tabbing through the field does not turn the billing city into
  the shopper's own.

  The field is rendered only when a listed method's service asks for a place
  in a city (a pickup point or an address, found by search or typed in): the
  selected method's service comes from the page's snapshot, every other
  method's default from `PhoenixKitEcommerce.shipping_service_in_effect/2`,
  asked again only when the list, the country or the selected method and
  service change (a lookup that fails counts as no city).

  Assigns `:shipping_city`: `%{shown?, value, draft, error, country,
  country_name, suggestion, signature}`; `suggestion` is what the pages pass
  to the picker.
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

    previous =
      Map.get(socket.assigns, :shipping_city) ||
        %{draft: nil, error: nil, signature: :none, shown?: false}

    explicit = Shop.cart_preferred_city(cart)
    signature = signature(cart, methods)

    shown? =
      if signature == previous.signature,
        do: previous.shown?,
        else: Enum.any?(methods, &city_wanted?(cart, &1, snapshot))

    assign(socket, :shipping_city, %{
      shown?: shown?,
      value: explicit || place_city(cart) || (billing && billing.city) || "",
      draft: previous.draft,
      error: previous.error,
      country: cart.shipping_country,
      country_name: CountryData.country_name(cart.shipping_country),
      suggestion: DestinationSuggestion.with_city(billing, explicit),
      signature: signature
    })
  end

  @doc """
  Takes the field's `phx-change`: the text is checked and kept as typed,
  nothing is stored.
  """
  @spec change(Socket.t(), map()) :: Socket.t()
  def change(socket, params) do
    text = text(params)
    error = if CartQuote.clean_city(text) == :error, do: invalid_message()

    update_field(socket, draft: text, error: error)
  end

  @doc """
  Takes the field's submit or blur: stores the city when it differs from what
  the field shows. `{:ok, cart, socket}` after a write, `{:noop, socket}` when
  there was nothing to store, `{:error, socket}` with the message in the field.
  """
  @spec commit(Socket.t(), map()) ::
          {:ok, map(), Socket.t()} | {:noop, Socket.t()} | {:error, Socket.t()}
  def commit(socket, params) do
    text = text(params)
    field = socket.assigns.shipping_city

    if String.trim(text) == field.value do
      {:noop, update_field(socket, draft: nil, error: nil)}
    else
      case Shop.set_cart_preferred_city(socket.assigns.cart, text) do
        {:ok, cart} ->
          {:ok, cart, update_field(socket, draft: nil, error: nil)}

        {:error, :invalid_destination} ->
          {:error, update_field(socket, draft: text, error: invalid_message())}

        {:error, _reason} ->
          message = gettext("The city could not be saved. Please try again.")
          {:error, update_field(socket, draft: text, error: message)}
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

  defp text(%{"city" => text}) when is_binary(text), do: text
  defp text(%{"value" => text}) when is_binary(text), do: text
  defp text(_params), do: ""

  # What decides whether the field is shown, beside the methods themselves.
  defp signature(_cart, []), do: nil

  defp signature(cart, methods) do
    {Enum.map(methods, &{&1.uuid, &1.updated_at, &1.metadata}), cart.shipping_country,
     cart.shipping_method_uuid, Shop.cart_shipping_service_key(cart)}
  end

  defp city_wanted?(cart, method, %{service: %Service{} = service})
       when method.uuid == cart.shipping_method_uuid,
       do: takes_city?(service)

  defp city_wanted?(cart, method, _snapshot) do
    case Shop.shipping_service_in_effect(cart, method) do
      {:ok, %Service{} = service} -> takes_city?(service)
      _none_or_failed -> false
    end
  end

  # A pickup point or an address is in a city, searched or typed in.
  defp takes_city?(%Service{destination: destination}),
    do: destination in [:pickup_point, :address]

  defp place_city(cart) do
    case Shop.cart_shipping_destination(cart) do
      %Destination{locality: %Locality{name: name}} when is_binary(name) and name != "" -> name
      _none -> nil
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
