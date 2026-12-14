defmodule PhoenixKitEcommerce.Web.CartPage do
  @moduledoc """
  Public cart page LiveView for E-Commerce module.

  Supports real-time cart synchronization across multiple browser tabs
  via PubSub subscription. When cart is updated in one tab, all other
  tabs receive the update automatically.
  """

  use PhoenixKitEcommerce.Web, :live_view

  require Logger

  alias PhoenixKit.Utils.Routes

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.CartItem
  alias PhoenixKitEcommerce.Errors
  alias PhoenixKitEcommerce.Events
  alias PhoenixKitEcommerce.ItemImage
  alias PhoenixKitEcommerce.NamePrefix
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.ProductSource
  alias PhoenixKitEcommerce.RelatedProducts
  alias PhoenixKitEcommerce.SelectedSpecs
  alias PhoenixKitEcommerce.ShippingMethod
  alias PhoenixKitEcommerce.Translations
  alias PhoenixKitEcommerce.Vocabulary
  alias PhoenixKitEcommerce.Web.Components.CrossSells
  alias PhoenixKitEcommerce.Web.Components.ShippingDestinationPicker
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.Components.ShopLayouts
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Web.ShippingCity
  alias PhoenixKitEcommerce.Web.ShippingEstimates
  alias PhoenixKitEcommerce.Web.ShippingRequote

  import PhoenixKitEcommerce.Web.Helpers,
    only: [format_price: 2, humanize_key: 1, get_current_user: 1]

  @impl true
  def mount(params, session, socket) do
    # The storefront of a DISABLED shop must not be browsable or purchasable;
    # only the order-confirmation page stays reachable (it is a receipt for an
    # already-placed order, not shopping). Admin pages are unaffected - that is
    # where the module gets re-enabled.
    if Shop.enabled?() do
      do_mount(params, session, socket)
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("The shop is currently unavailable"))
       # The HOST's root, not Routes.path("/") - that prepends the
       # PhoenixKit prefix ("/phoenix_kit/"), which no route serves.
       |> push_navigate(to: "/")}
    end
  end

  defp do_mount(_params, session, socket) do
    # Get session_id from session (for guest users)
    session_id = session["shop_session_id"] || generate_session_id()

    # Get current language for localized URLs
    current_language =
      (socket.assigns[:current_locale] || Translations.default_language())
      |> Helpers.put_content_locale()

    # Get current user if logged in
    user = get_current_user(socket)
    user_uuid = if user, do: user.uuid, else: nil

    # Get or create cart. Since `Cart.changeset/2` began requiring
    # `:currency`, this can FAIL: a shop whose Billing currency table has no
    # default row resolves `nil` and the changeset rejects it. That is the
    # intended loud failure, but it must not reach a shopper as a MatchError
    # crashing the page — the shop is simply not open for business yet.
    # Before the cart is read (real-time sync across tabs): an update landing
    # between a read and a later subscription would never reach this page.
    if connected?(socket), do: Events.subscribe_to_cart_of(user_uuid, session_id)

    case Shop.get_or_create_cart(user_uuid: user_uuid, session_id: session_id) do
      {:ok, cart} -> mount_with_cart(socket, cart, session_id, current_language)
      {:error, _reason} -> {:ok, shop_unavailable(socket)}
    end
  end

  # The same exit the disabled-shop gate in `mount/3` takes: a flash on the
  # HOST's root, not `Routes.path("/")`.
  defp shop_unavailable(socket) do
    socket
    |> put_flash(:error, gettext("The shop is currently unavailable"))
    |> push_navigate(to: "/")
  end

  defp mount_with_cart(socket, cart, session_id, current_language) do
    {socket, cart} = Helpers.cart_in_request_currency(socket, cart)
    cart = cart |> rebase_cart() |> refresh_pay_on_delivery_shipping()

    # Shipping selection only happens on this page when it hasn't been
    # skipped entirely and the shop's configured selection position is
    # "cart" (vs. "checkout"). When it's not required here, skip fetching
    # methods and auto-selecting one - `assign_cart_state/2` mirrors this
    # same gate so a later PubSub update can't resurrect the selector.
    cart =
      if shipping_required_here?() do
        # Get available shipping methods
        shipping_methods = Shop.get_available_shipping_methods(cart)

        # Auto-select cheapest shipping method if none selected
        {:ok, cart} = Shop.auto_select_shipping_method(cart, shipping_methods)
        cart
      else
        cart
      end

    # Check if user is authenticated
    authenticated = not is_nil(socket.assigns[:phoenix_kit_current_user])

    socket =
      socket
      |> assign(:page_title, gettext("Shopping Cart"))
      |> assign(:session_id, session_id)
      |> assign(:authenticated, authenticated)
      |> assign(:current_language, current_language)
      |> assign(:locale, Gettext.get_locale(PhoenixKitEcommerce.Gettext))
      |> assign_cart_state(cart)

    {:ok, socket}
  end

  @impl true
  def handle_event("update_quantity", %{"item_uuid" => item_uuid, "quantity" => quantity}, socket) do
    quantity = quantity |> Helpers.parse_int(1) |> max(1) |> min(CartItem.max_quantity())

    update_item_quantity(socket, item_uuid, quantity)
  end

  def handle_event("update_quantity", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("remove_item", %{"item_uuid" => item_uuid}, socket) do
    item = Enum.find(socket.assigns.cart.items, &(&1.uuid == item_uuid))

    if item do
      case Shop.remove_from_cart(item) do
        {:ok, updated_cart} ->
          {:noreply,
           socket
           |> assign_cart_state(updated_cart)
           |> put_flash(:info, gettext("Item removed from cart"))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to remove item"))}
      end
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_shipping", %{"method_uuid" => method_uuid}, socket) do
    method = Enum.find(socket.assigns.shipping_methods, &(&1.uuid == method_uuid))
    cart = socket.assigns.cart

    if method do
      # Country will be set at checkout based on billing info
      case Shop.set_cart_shipping(cart, method, nil) do
        {:ok, updated_cart} ->
          {:noreply, put_cart(socket, updated_cart)}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to set shipping method"))}
      end
    else
      {:noreply, socket}
    end
  end

  # The "Deliver to" field: checked while typed, stored on Enter or blur.
  @impl true
  def handle_event("deliver_to_change", params, socket),
    do: {:noreply, ShippingCity.change(socket, params)}

  @impl true
  def handle_event("deliver_to", params, socket) do
    case ShippingCity.commit(socket, params) do
      {:ok, cart, socket} -> {:noreply, put_cart(socket, cart)}
      {_noop_or_error, socket} -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("proceed_to_checkout", _params, socket) do
    cart = socket.assigns.cart

    cond do
      cart.items == [] ->
        {:noreply, put_flash(socket, :error, gettext("Your cart is empty"))}

      is_nil(cart.shipping_method_uuid) and socket.assigns.requires_shipping and
        socket.assigns.shipping_required_here and socket.assigns.skip_mode == :off ->
        {:noreply, put_flash(socket, :error, gettext("Please select a shipping method"))}

      true ->
        {:noreply, push_navigate(socket, to: Shop.checkout_url(socket.assigns.current_language))}
    end
  end

  # "Add" on a cross-sell card. Only a product the block offers right now and
  # that needs no choice goes in; anything else is ignored.
  @impl true
  def handle_event("add_cross_sell", %{"uuid" => uuid}, socket) when is_binary(uuid) do
    # Product edits do not broadcast to this cart. Recheck the offer,
    # visibility, availability and options before trusting an old button.
    socket = assign_cross_sells(socket, Shop.get_cart(socket.assigns.cart.uuid))
    product = Enum.find(socket.assigns.cross_sells, &(&1.uuid == uuid))

    if product && MapSet.member?(socket.assigns.cross_sell_quick, uuid) do
      add_cross_sell(socket, product)
    else
      {:noreply, socket}
    end
  end

  # Last, so it shadows nothing: an event this page does not know, or a
  # known one whose payload is not the shape its clause takes.
  def handle_event(event, _params, socket), do: Helpers.ignore_event(event, socket)

  # Into the shopper's ACTIVE cart, read afresh: the one this page holds may
  # have been converted into an order meanwhile (another tab, the checkout).
  # `add_to_cart` rechecks its status under lock if checkout wins after this read.
  defp add_cross_sell(socket, product) do
    user = get_current_user(socket)

    with {:ok, cart} <-
           Shop.get_or_create_cart(
             user_uuid: user && user.uuid,
             session_id: socket.assigns.session_id
           ),
         {:ok, updated_cart} <-
           Shop.add_to_cart(cart, product, 1, language: socket.assigns.current_language) do
      {:noreply,
       socket
       |> assign_cart_state(updated_cart)
       |> put_flash(:info, gettext("Item added to cart"))}
    else
      {:error, code, detail} ->
        Logger.warning("[Shop] could not add a cross-sell: #{inspect({code, detail})}")
        {:noreply, put_flash(socket, :error, gettext("Could not add this item to your cart"))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not add this item to your cart"))}
    end
  end

  # The offers, and which of them can go straight into the cart (worked out
  # once here, not per card on every render).
  defp assign_cross_sells(socket, cart) do
    offers = cross_sells_for(cart, socket.assigns[:current_language])

    quick =
      for product <- offers, CrossSells.quick_add?(product), into: MapSet.new(), do: product.uuid

    socket |> assign(:cross_sells, offers) |> assign(:cross_sell_quick, quick)
  end

  # What the cart offers on top of its lines: the cross-sell lists of the
  # products in it, minus what is already in it. A line whose product is gone
  # (no `product_uuid`, no catalogue item uuid) offers nothing.
  defp cross_sells_for(%{items: items}, language) when is_list(items) do
    uuids = items |> Enum.map(&line_product_uuid/1) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    if uuids == [] do
      []
    else
      by_uuid = uuids |> ProductSource.current().list_products_by_ids() |> Map.new(&{&1.uuid, &1})
      in_cart = Enum.flat_map(uuids, &List.wrap(Map.get(by_uuid, &1)))

      RelatedProducts.cross_sells(in_cart, exclude: uuids, language: language)
    end
  end

  defp cross_sells_for(_cart, _language), do: []

  # A legacy line points at its product; a catalogue line has no product row
  # and carries the item's uuid in its metadata snapshot.
  defp line_product_uuid(%{product_uuid: uuid}) when is_binary(uuid), do: uuid

  defp line_product_uuid(%{metadata: %{"catalogue_item_uuid" => uuid}}) when is_binary(uuid),
    do: uuid

  defp line_product_uuid(_line), do: nil

  # One choke point for "the cart changed": refresh available methods,
  # drop a selection the cart has outgrown (or stopped needing), and keep
  # the requires-shipping flag the template gates on. Without the clearing,
  # a method that fell out of eligibility stayed selected at zero cost and
  # checkout ran into an inevitable conversion failure.
  #
  # Also the single place PubSub-driven cart updates (handle_info) run
  # through, so shipping methods are only (re)fetched here under the same
  # `shipping_required_here?/0` gate `do_mount/2` applies before its own
  # fetch+auto-select - otherwise a `:cart_updated` broadcast landing after
  # an admin flips the position to "checkout" would resurrect the cart-page
  # selector.
  defp assign_cart_state(socket, cart) do
    requires_shipping = Shop.cart_requires_shipping?(cart)
    skip_mode = Shop.shipping_skip_mode()
    position = Shop.shipping_selection_position()
    shipping_required_here = skip_mode != :always and position == :cart

    shipping_methods = load_shipping_methods(cart, requires_shipping, shipping_required_here)

    {cart, socket} =
      reconcile_shipping_selection(
        cart,
        socket,
        requires_shipping,
        shipping_required_here,
        shipping_methods
      )

    socket
    |> assign_cart(cart)
    |> assign_cross_sells(cart)
    |> assign(:shipping_methods, shipping_methods)
    |> assign(:requires_shipping, requires_shipping)
    |> assign(:skip_mode, skip_mode)
    |> assign(:shipping_position, position)
    |> assign(:shipping_required_here, shipping_required_here)
    |> assign_shipping_view()
  end

  defp put_cart(socket, cart) do
    socket |> assign_cart(cart) |> assign_shipping_view()
  end

  # The cart and the currency it is in: the page shows the cart exactly as the
  # cart row is, so a cart another tab or domain brought into another currency
  # is shown with that currency's symbol. A page never re-denominates on a
  # broadcast; only a mount does (`Helpers.cart_in_request_currency/2`).
  defp assign_cart(socket, cart) do
    socket
    |> assign(:cart, cart)
    |> assign(:currency, Shop.currency_for_code(cart.currency))
  end

  # The shipping of the cart is worked out HERE, when the cart changes, and
  # handed to the render: packing, the request hash, the service list and the
  # provider's check of the destination are too much to redo on every render.
  # Nothing is worked out for a page that does not pick the shipping.
  defp assign_shipping_view(%{assigns: %{shipping_required_here: true}} = socket) do
    %{cart: cart, shipping_methods: methods} = socket.assigns
    snapshot = Shop.shipping_quote_snapshot(cart)

    presented =
      Map.new(methods, fn method ->
        presented =
          if method.uuid == cart.shipping_method_uuid and snapshot.presented,
            do: snapshot.presented,
            else: Shop.present_shipping_method(cart, method)

        {method.uuid, presented}
      end)

    socket
    |> assign(:shipping_snapshot, snapshot)
    |> assign(:shipping_presented, presented)
    |> ShippingEstimates.refresh(methods, snapshot)
    |> ShippingCity.assign_city(methods, snapshot, nil)
  end

  defp assign_shipping_view(socket) do
    socket
    |> assign(:shipping_snapshot, Shop.shipping_quote_snapshot(socket.assigns.cart, nil))
    |> assign(:shipping_presented, %{})
    |> ShippingEstimates.refresh([], nil)
    |> ShippingCity.assign_city([], nil, nil)
  end

  # Available shipping methods are only fetched when shipping is both
  # needed by the cart's contents and meant to be picked on this page -
  # same gate `do_mount/2` applies before its own fetch+auto-select.
  defp load_shipping_methods(cart, requires_shipping, shipping_required_here) do
    if requires_shipping and shipping_required_here do
      Shop.get_available_shipping_methods(cart)
    else
      []
    end
  end

  # Drops a shipping selection the cart has outgrown (or stopped needing)
  # so a method that fell out of eligibility can't stay selected at zero
  # cost and run checkout into an inevitable conversion failure.
  defp reconcile_shipping_selection(
         cart,
         socket,
         requires_shipping,
         shipping_required_here,
         shipping_methods
       ) do
    cond do
      is_nil(cart.shipping_method_uuid) ->
        {cart, socket}

      not requires_shipping ->
        drop_shipping_selection(cart, socket)

      not shipping_required_here ->
        {cart, socket}

      Enum.any?(shipping_methods, &(&1.uuid == cart.shipping_method_uuid)) ->
        {cart, socket}

      true ->
        drop_shipping_selection(
          cart,
          socket,
          gettext(
            "The selected shipping method is no longer available for this cart - please pick another"
          )
        )
    end
  end

  # Clears the cart's shipping selection, optionally flashing an error
  # explaining why. Leaves cart/socket untouched if the clear fails.
  defp drop_shipping_selection(cart, socket, flash_message \\ nil) do
    case Shop.clear_cart_shipping(cart) do
      {:ok, cleared} ->
        socket = if flash_message, do: put_flash(socket, :error, flash_message), else: socket
        {cleared, socket}

      _ ->
        {cart, socket}
    end
  end

  # Shipping selection only happens on the cart page when it hasn't been
  # skipped entirely (`skip_mode != :always`) and the shop's configured
  # selection position is "cart" (vs. "checkout").
  defp shipping_required_here? do
    Shop.shipping_skip_mode() != :always and Shop.shipping_selection_position() == :cart
  end

  defp update_item_quantity(socket, item_uuid, quantity) do
    item = Enum.find(socket.assigns.cart.items, &(&1.uuid == item_uuid))

    if item do
      case Shop.update_cart_item(item, quantity) do
        {:ok, updated_cart} ->
          {:noreply, assign_cart_state(socket, updated_cart)}

        {:error, {:insufficient_stock, _lines} = reason} ->
          {:noreply, put_flash(socket, :error, Errors.message(reason))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to update quantity"))}
      end
    else
      {:noreply, socket}
    end
  end

  # ============================================
  # PUBSUB EVENT HANDLERS
  # ============================================

  @impl true
  def handle_info({:cart_updated, cart}, socket) do
    {:noreply, assign_cart_state(socket, cart)}
  end

  @impl true
  def handle_info({:item_added, cart, _item}, socket) do
    {:noreply, assign_cart_state(socket, cart)}
  end

  @impl true
  def handle_info({:item_removed, cart, _item_id}, socket) do
    {:noreply, assign_cart_state(socket, cart)}
  end

  @impl true
  def handle_info({:quantity_updated, cart, _item}, socket) do
    {:noreply, assign_cart_state(socket, cart)}
  end

  @impl true
  def handle_info({:shipping_selected, cart}, socket) do
    if ShippingRequote.same_cart?(cart, socket.assigns.cart) do
      {:noreply, socket}
    else
      {:noreply, put_cart(socket, cart)}
    end
  end

  # The picker says the answer may have changed without the cart (the delivery
  # options were asked for again, the carrier refused the request).
  @impl true
  def handle_info(:shipping_recheck, socket) do
    {:noreply, assign_shipping_view(socket)}
  end

  @impl true
  def handle_info({:payment_selected, cart}, socket) do
    {:noreply, put_cart(socket, cart)}
  end

  @impl true
  def handle_info({:cart_cleared, cart}, socket) do
    {:noreply, assign_cart_state(socket, cart)}
  end

  @impl true
  def handle_info({:shipping_estimates_wave, _ref} = message, socket),
    do: {:noreply, ShippingEstimates.handle_info(message, socket)}

  def handle_info({:shipping_estimate, _wave, _uuid, _key, _answer} = message, socket),
    do: {:noreply, ShippingEstimates.handle_info(message, socket)}

  # Catch-all: an unrecognised message must not take the LiveView down.
  #
  # Every clause above matches a specific broadcast shape, so ANY message
  # outside that set — a new event added to `Events`, a late reply, a
  # library-sent message — crashed the mounted view. `Events` already
  # publishes some events to two topics, and this module subscribes to
  # more than one, so adding a single new event shape would have started
  # crashing live sessions with no change here at all.
  @impl true
  def handle_info(message, socket), do: Helpers.ignore_message(message, socket)

  @impl true
  def handle_async(:shipping_estimates, result, socket),
    do: {:noreply, ShippingEstimates.handle_async(result, socket)}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :shipping_pending, shipping_pending?(assigns))

    ~H"""
    <ShopLayouts.shop_layout {assigns}>
      <%!-- Page container — see shop_catalog.ex. This page and the catalog were
           the two that never had one, and relied on the module-owned layout's
           padding until that layout was removed. --%>
      <div class="p-6 max-w-7xl mx-auto">
        <%!-- Header --%>
        <header class="mb-6">
          <div class="flex items-start gap-4">
            <.link
              navigate={Shop.catalog_url(@current_language)}
              class="btn btn-ghost btn-sm"
            >
              <.icon name="hero-arrow-left" class="w-4 h-4" />
            </.link>
            <div class="flex-1 min-w-0">
              <h1 class="text-3xl font-bold text-base-content">{gettext("Shopping Cart")}</h1>
              <p class="text-base-content/70 mt-1">{gettext("Review your items before checkout")}</p>
            </div>
          </div>
        </header>

        <div class="grid grid-cols-1 lg:grid-cols-3 gap-8">
          <%!-- Cart Items --%>
          <div class="lg:col-span-2">
            <%= if @cart.items == [] do %>
              <div class="card bg-base-100 shadow-xl">
                <div class="card-body text-center py-16">
                  <.icon name="hero-shopping-cart" class="w-16 h-16 mx-auto mb-4 opacity-30" />
                  <h2 class="text-xl font-medium text-base-content/60">{gettext("Your cart is empty")}</h2>
                  <p class="text-base-content/50 mb-6">{Vocabulary.add_some_to_start()}</p>
                  <.link navigate={Shop.catalog_url(@current_language)} class="btn btn-primary">
                    {Vocabulary.browse_cta()}
                  </.link>
                </div>
              </div>
            <% else %>
              <div class="card bg-base-100 shadow-xl">
                <div class="card-body p-0">
                  <div class="overflow-x-auto">
                    <table class="table">
                      <thead>
                        <tr>
                          <th class="w-1/2">{Vocabulary.item_column()}</th>
                          <th class="text-center">{gettext("Quantity")}</th>
                          <th class="text-right">{gettext("Price")}</th>
                          <th></th>
                        </tr>
                      </thead>
                      <tbody>
                        <%= for item <- @cart.items do %>
                          <% display_title = NamePrefix.strip(item.product_title) %>
                          <tr>
                            <td>
                              <div class="flex items-center gap-4">
                                <% item_image = ItemImage.url(item) %>
                                <%= if item_image do %>
                                  <%= if item.product_slug do %>
                                    <.link
                                      navigate={product_item_url(item, @current_language)}
                                      class="w-16 h-16 bg-base-200 rounded-lg overflow-hidden flex-shrink-0 block"
                                    >
                                      <img
                                        src={item_image}
                                        alt={display_title}
                                        class="w-full h-full object-cover"
                                      />
                                    </.link>
                                  <% else %>
                                    <div class="w-16 h-16 bg-base-200 rounded-lg overflow-hidden flex-shrink-0">
                                      <img
                                        src={item_image}
                                        alt={display_title}
                                        class="w-full h-full object-cover"
                                      />
                                    </div>
                                  <% end %>
                                <% else %>
                                  <%= if item.product_slug do %>
                                    <.link
                                      navigate={product_item_url(item, @current_language)}
                                      class="w-16 h-16 bg-base-200 rounded-lg flex items-center justify-center flex-shrink-0 block"
                                    >
                                      <.icon name="hero-cube" class="w-8 h-8 opacity-30" />
                                    </.link>
                                  <% else %>
                                    <div class="w-16 h-16 bg-base-200 rounded-lg flex items-center justify-center flex-shrink-0">
                                      <.icon name="hero-cube" class="w-8 h-8 opacity-30" />
                                    </div>
                                  <% end %>
                                <% end %>
                                <div>
                                  <div class="font-medium">
                                    <%= if item.product_slug do %>
                                      <.link
                                        navigate={product_item_url(item, @current_language)}
                                        class="hover:text-primary transition-colors"
                                      >
                                        {display_title}
                                      </.link>
                                    <% else %>
                                      {display_title}
                                    <% end %>
                                  </div>
                                  <%= if item.product_sku do %>
                                    <div class="text-xs text-base-content/50">
                                      SKU: {item.product_sku}
                                    </div>
                                  <% end %>
                                  <%= if item.selected_specs && item.selected_specs != %{} do %>
                                    <div class="text-xs text-base-content/60 mt-1">
                                      <%= for {key, value} <- SelectedSpecs.labels(item) do %>
                                        <span class="inline-block mr-2">
                                          <span class="font-medium">{humanize_key(key)}:</span>
                                          <span>{value}</span>
                                        </span>
                                      <% end %>
                                    </div>
                                  <% end %>
                                  <%= if item.compare_at_price && Decimal.compare(item.compare_at_price, item.unit_price) == :gt do %>
                                    <div class="text-xs">
                                      <span class="line-through text-base-content/40">
                                        {format_price(item.compare_at_price, @currency)}
                                      </span>
                                      <span class="text-success ml-1">{gettext("On sale!")}</span>
                                    </div>
                                  <% end %>
                                </div>
                              </div>
                            </td>
                            <td class="text-center">
                              <form id={"cart-quantity-form-#{item.uuid}"} phx-change="update_quantity" class="inline">
                                <input type="hidden" name="item_uuid" value={item.uuid} />
                                <input
                                  type="number"
                                  name="quantity"
                                  value={item.quantity}
                                  min="1"
                                  class="input input-sm w-20 text-center"
                                />
                              </form>
                            </td>
                            <td class="text-right">
                              <% line_por = PriceDisplay.line_on_request?(item) %>
                              <div class="font-semibold">
                                {PriceDisplay.render(nil, @currency, :cart,
                                  amount: item.line_total,
                                  unit: nil,
                                  on_request: line_por
                                )}
                              </div>
                              <%!-- The per-unit line is redundant once the amount
                                   is suppressed, and "Price on request each"
                                   reads as nonsense. --%>
                              <%= unless line_por do %>
                                <div class="text-xs text-base-content/50">
                                  {gettext("%{price} each",
                                    price:
                                      PriceDisplay.render(nil, @currency, :cart,
                                        amount: item.unit_price,
                                        unit: (item.metadata || %{})["price_unit"]
                                      )
                                  )}
                                </div>
                              <% end %>
                            </td>
                            <td>
                              <button
                                phx-click="remove_item"
                                phx-disable-with="…"
                                phx-value-item_uuid={item.uuid}
                                class="btn btn-ghost btn-sm text-error"
                              >
                                <.icon name="hero-trash" class="w-4 h-4" />
                              </button>
                            </td>
                          </tr>
                        <% end %>
                      </tbody>
                    </table>
                  </div>
                </div>
              </div>
            <% end %>

            <CrossSells.block
              :if={@cart.items != []}
              products={@cross_sells}
              quick={@cross_sell_quick}
              currency={@currency}
              language={@current_language}
            />

            <%!-- Shipping Section (digital-only carts don't ship; also hidden
            when shipping selection is skipped or happens at checkout) --%>
            <%= if @cart.items != [] && @requires_shipping && @shipping_required_here do %>
              <div id="cart-shipping-methods" class="card bg-base-100 shadow-xl mt-6">
                <div class="card-body">
                  <h2 class="card-title mb-4">{gettext("Shipping Method")}</h2>

                  <%= if @shipping_methods == [] do %>
                    <div class="alert alert-warning">
                      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
                      <span>{gettext("No shipping methods available for your selection")}</span>
                    </div>
                  <% else %>
                    <ShippingDisplay.estimates_status
                      id="cart-shipping-status"
                      estimates={@shipping_estimate_rows}
                    />
                    <ShippingCity.deliver_to
                      :if={@shipping_city.shown?}
                      id="cart-deliver-to"
                      city={@shipping_city}
                    />

                    <div id="cart-shipping-method-list" class="space-y-3">
                      <%= for method <- @shipping_methods do %>
                        <div class="space-y-2">
                          <label class={[
                            "flex items-center gap-4 p-4 border rounded-lg cursor-pointer transition-colors",
                            if(@cart.shipping_method_uuid == method.uuid,
                              do: "border-primary bg-primary/5",
                              else: "border-base-300 hover:border-primary/50"
                            )
                          ]}>
                            <input
                              type="radio"
                              name="shipping_method"
                              value={method.uuid}
                              checked={@cart.shipping_method_uuid == method.uuid}
                              phx-click="select_shipping"
                              phx-value-method_uuid={method.uuid}
                              class="radio radio-primary"
                            />
                            <div class="flex-1">
                              <div class="font-medium">{method.name}</div>
                              <%= if method.description do %>
                                <div class="text-sm text-base-content/60">{method.description}</div>
                              <% end %>
                              <%= if estimate = ShippingMethod.delivery_estimate(method) do %>
                                <div class="text-sm text-base-content/50">{estimate}</div>
                              <% end %>
                            </div>
                            <%!-- `method.price` and the free threshold are BASE
                                 amounts; the cart is in its own currency. --%>
                            <ShippingDisplay.method_price
                              id={"cart-shipping-price-#{method.uuid}"}
                              class="text-right"
                              presented={@shipping_presented[method.uuid]}
                              estimate={@shipping_estimate_rows[method.uuid]}
                              currency={@currency}
                            />
                          </label>

                          <%!-- Where a carrier-priced method delivers, and what
                               it charges. --%>
                          <.live_component
                            :if={
                              @cart.shipping_method_uuid == method.uuid and
                                ShippingMethod.calculated?(method)
                            }
                            module={ShippingDestinationPicker}
                            id={"shipping-picker-#{method.uuid}"}
                            cart={@cart}
                            method={method}
                            snapshot={@shipping_snapshot}
                            locale={@locale}
                            currency={@currency}
                            suggestion={@shipping_city.suggestion}
                          />
                        </div>
                      <% end %>
                    </div>
                  <% end %>
                </div>
              </div>
            <% end %>
          </div>

          <%!-- Order Summary --%>
          <div class="lg:col-span-1">
            <div class="card bg-base-100 shadow-xl sticky top-6">
              <div class="card-body">
                <h2 class="card-title mb-4">{gettext("Order Summary")}</h2>

                <div class="space-y-3 text-sm">
                  <div class="flex justify-between">
                    <span class="text-base-content/70">
                      {ngettext("Subtotal (%{count} item)", "Subtotal (%{count} items)",
                        @cart.items_count || 0,
                        count: @cart.items_count || 0
                      )}
                    </span>
                    <span>{format_price(@cart.subtotal, @currency)}</span>
                  </div>

                  <div id="cart-summary-shipping" class="flex justify-between">
                    <span class="text-base-content/70">{gettext("Shipping")}</span>
                    <%= if !@requires_shipping do %>
                      <span class="text-base-content/50">{gettext("Not needed")}</span>
                    <% else %>
                    <%= cond do %>
                      <% is_nil(@cart.shipping_method_uuid) -> %>
                        <span class="text-base-content/50">{gettext("Select method")}</span>
                      <% @shipping_pending and @shipping_snapshot.status == :unavailable -> %>
                        <span class="text-error">{gettext("Not available")}</span>
                      <% @shipping_pending -> %>
                        <span class="text-base-content/50">{gettext("To be calculated")}</span>
                      <% PriceDisplay.cart_shipping_pay_on_delivery?(@cart) -> %>
                        <span>{gettext("Paid on delivery")}</span>
                      <% Decimal.compare(@cart.shipping_amount || Decimal.new("0"), Decimal.new("0")) == :eq -> %>
                        <span class="text-success">{gettext("FREE")}</span>
                      <% true -> %>
                        <span>{format_price(@cart.shipping_amount, @currency)}</span>
                    <% end %>
                    <% end %>
                  </div>

                  <%= if @cart.discount_amount && Decimal.compare(@cart.discount_amount, Decimal.new("0")) == :gt do %>
                    <div class="flex justify-between text-success">
                      <span>{gettext("Discount")}</span>
                      <span>-{format_price(@cart.discount_amount, @currency)}</span>
                    </div>
                  <% end %>

                  <%= if @cart.tax_amount && Decimal.compare(@cart.tax_amount, Decimal.new("0")) == :gt do %>
                    <div class="flex justify-between">
                      <span class="text-base-content/70">{gettext("Tax")}</span>
                      <span>{format_price(@cart.tax_amount, @currency)}</span>
                    </div>
                  <% end %>

                  <div class="divider my-2"></div>

                  <div id="cart-summary-total" class="flex justify-between text-lg font-bold">
                    <span>{gettext("Total")}</span>
                    <span>
                      <span :if={@shipping_pending}>≈</span>
                      {format_price(@cart.total, @currency)}
                    </span>
                  </div>

                  <%!-- The total of a cart whose carrier-priced delivery is not
                        settled carries the price of the method as a placeholder:
                        said so. --%>
                  <p
                    :if={@shipping_pending and @shipping_snapshot.status != :unavailable}
                    id="cart-summary-total-estimate"
                    class="text-xs text-base-content/60"
                  >
                    {gettext("The delivery cost is still to be calculated: the total will change.")}
                  </p>

                  <%!-- An on-request line contributes 0 to every figure above, so
                        a cart holding one shows a total that is not the bill. The
                        amount stays as billing computed it; what it leaves out is
                        stated. --%>
                  <%= if PriceDisplay.any_line_on_request?(@cart.items) do %>
                    <p class="text-xs text-base-content/60">
                      {gettext(
                        "Items priced on request are not included in this total."
                      )}
                    </p>
                  <% end %>

                  <%= if @requires_shipping && PriceDisplay.cart_shipping_pay_on_delivery?(@cart) do %>
                    <p id="cart-shipping-pay-on-delivery-note" class="text-xs text-base-content/60">
                      {gettext(
                        "Shipping is not included in this total: you pay the carrier at their rates on delivery."
                      )}
                    </p>
                  <% end %>
                </div>

                <button
                  id="proceed-to-checkout"
                  phx-click="proceed_to_checkout"
                  class="btn btn-primary btn-block mt-6"
                  disabled={
                    @cart.items == [] ||
                      (is_nil(@cart.shipping_method_uuid) && @requires_shipping &&
                         @shipping_required_here && @skip_mode == :off)
                  }
                >
                  <.icon name="hero-credit-card" class="w-5 h-5 mr-2" /> {gettext("Proceed to Checkout")}
                </button>

                <%= if @cart.items != [] do %>
                  <p class="text-xs text-center text-base-content/50 mt-3">
                    {gettext("Secure checkout powered by PhoenixKit")}
                  </p>
                <% end %>
              </div>
            </div>
          </div>
        </div>
      </div>
    </ShopLayouts.shop_layout>
    """
  end

  # Private helpers

  # A method switched to pay-on-delivery after this cart picked it leaves
  # the old fee in the cart's stored totals. A failed refresh (the cart was
  # converted meanwhile) keeps the cart as loaded; the summary then shows
  # the amount it actually holds - see `PriceDisplay.cart_shipping_pay_on_delivery?/1`.
  # A cart frozen against a previous base currency is rebased by the context
  # whenever it is written to; a shopper who only LOOKS at it must not see
  # the old figures either. A cart that cannot be rebased is shown as it is.
  defp rebase_cart(cart) do
    case Shop.rebase_cart(cart) do
      {:ok, rebased} -> rebased
      _ -> cart
    end
  end

  defp refresh_pay_on_delivery_shipping(cart) do
    case Shop.refresh_pay_on_delivery_shipping(cart) do
      {:ok, refreshed} -> refreshed
      _ -> cart
    end
  end

  # A carrier-priced method whose delivery place or price is not settled yet:
  # its amount is not known, so the summary says so rather than show the
  # price of the method.
  defp shipping_pending?(%{
         cart: cart,
         requires_shipping: true,
         shipping_required_here: true,
         shipping_snapshot: %{blocks?: true}
       })
       when not is_nil(cart.shipping_method_uuid),
       do: not ShippingMethod.pay_on_delivery?(cart.shipping_method)

  defp shipping_pending?(_assigns), do: false

  defp generate_session_id do
    :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  end

  defp product_item_url(item, language) do
    Routes.path("/shop/product/#{item.product_slug}", locale: Shop.url_locale(language))
  end
end
