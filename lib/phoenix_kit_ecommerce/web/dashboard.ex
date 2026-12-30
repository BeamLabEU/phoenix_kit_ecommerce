defmodule PhoenixKitEcommerce.Web.Dashboard do
  @moduledoc """
  E-Commerce module dashboard LiveView.

  Displays e-commerce statistics and quick access to management features.
  """

  use PhoenixKitEcommerce.Web, :live_view

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OnlinePayment
  alias PhoenixKitEcommerce.Web.Helpers

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(30_000, self(), :refresh_stats)

    stats = Shop.get_dashboard_stats()

    socket =
      socket
      |> assign(:page_title, gettext("E-Commerce"))
      |> assign(:stats, stats)
      |> assign(:enabled, Shop.enabled?())
      |> assign_payment_health()

    {:ok, socket}
  end

  # Only the buyer meets a payment method checkout cannot use, so the shop owner
  # is told here: which active online methods are not offered, and whether no
  # method at all can take a payment in the shop's currency.
  defp assign_payment_health(socket) do
    active = PhoenixKitBilling.list_active_payment_options()
    currency = Shop.get_default_currency_code()

    socket
    |> assign(:shop_currency, currency)
    |> assign(:payment_blocked?, OnlinePayment.none_supported?(active, currency))
    |> assign(:unusable_payment_options, OnlinePayment.unusable_online_options(active, currency))
  end

  @impl true
  def handle_info(:refresh_stats, socket) do
    stats = Shop.get_dashboard_stats()
    {:noreply, assign(socket, :stats, stats)}
  end

  @impl true
  def handle_info(message, socket), do: Helpers.ignore_message(message, socket)

  @impl true
  def render(assigns) do
    ~H"""
      <div class="container flex-col mx-auto px-4 py-6 max-w-7xl">
        <.admin_page_header
          back={Routes.path("/admin")}
          title={gettext("E-Commerce")}
          subtitle={gettext("Manage your e-commerce store")}
        />

        <div
          :if={@payment_blocked?}
          id="shop-payment-blocked"
          role="alert"
          class="alert alert-error mb-6"
        >
          <.icon name="hero-exclamation-triangle" class="w-6 h-6" />
          <div>
            <h3 class="font-bold">{gettext("Buyers cannot pay for orders")}</h3>
            <p class="text-sm">
              {gettext(
                "No active payment method can take a payment in %{currency}, so checkout refuses every order with something to pay. Switch on and set up a payment provider that takes it.",
                currency: @shop_currency
              )}
            </p>
          </div>
          <.link navigate={Routes.path("/admin/settings/billing/providers")} class="btn btn-sm">
            {gettext("Payment providers")}
          </.link>
        </div>

        <div
          :if={not @payment_blocked? and @unusable_payment_options != []}
          id="shop-payment-options-unusable"
          role="alert"
          class="alert alert-warning mb-6"
        >
          <.icon name="hero-exclamation-triangle" class="w-6 h-6" />
          <div>
            <h3 class="font-bold">
              {gettext("Not offered at checkout: %{methods}",
                methods: Enum.map_join(@unusable_payment_options, ", ", & &1.name)
              )}
            </h3>
            <p class="text-sm">
              {gettext(
                "These payment methods are active but cannot take a payment in %{currency}: the provider is switched off or not set up, has no pay button (PayPal), or uses another currency.",
                currency: @shop_currency
              )}
            </p>
          </div>
          <.link navigate={Routes.path("/admin/settings/billing/providers")} class="btn btn-sm">
            {gettext("Payment providers")}
          </.link>
        </div>

        <%!-- Controls Bar --%>
        <div class="bg-base-200 rounded-lg p-6 mb-6">
          <div class="flex flex-col lg:flex-row gap-4 justify-end">
            <.link navigate={Routes.path("/admin/shop/products/new")} class="btn btn-primary">
              <.icon name="hero-plus" class="w-4 h-4 mr-2" /> {gettext("Add Product")}
            </.link>
          </div>
        </div>

        <%!-- Stats Grid --%>
        <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-6 mb-8">
          <%!-- Total Products --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <div class="flex items-center justify-between">
                <div>
                  <p class="text-base-content/70 text-sm">{gettext("Total Products")}</p>
                  <p class="text-3xl font-bold text-base-content">{@stats.total_products}</p>
                </div>
                <div class="bg-primary/10 p-3 rounded-lg">
                  <.icon name="hero-cube" class="w-8 h-8 text-primary" />
                </div>
              </div>
            </div>
          </div>

          <%!-- Active Products --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <div class="flex items-center justify-between">
                <div>
                  <p class="text-base-content/70 text-sm">{gettext("Active Products")}</p>
                  <p class="text-3xl font-bold text-success">{@stats.active_products}</p>
                </div>
                <div class="bg-success/10 p-3 rounded-lg">
                  <.icon name="hero-check-circle" class="w-8 h-8 text-success" />
                </div>
              </div>
            </div>
          </div>

          <%!-- Draft Products --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <div class="flex items-center justify-between">
                <div>
                  <p class="text-base-content/70 text-sm">{gettext("Draft Products")}</p>
                  <p class="text-3xl font-bold text-warning">{@stats.draft_products}</p>
                </div>
                <div class="bg-warning/10 p-3 rounded-lg">
                  <.icon name="hero-pencil-square" class="w-8 h-8 text-warning" />
                </div>
              </div>
            </div>
          </div>

          <%!-- Categories --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <div class="flex items-center justify-between">
                <div>
                  <p class="text-base-content/70 text-sm">{gettext("Categories")}</p>
                  <p class="text-3xl font-bold text-base-content">{@stats.total_categories}</p>
                </div>
                <div class="bg-info/10 p-3 rounded-lg">
                  <.icon name="hero-folder" class="w-8 h-8 text-info" />
                </div>
              </div>
            </div>
          </div>
        </div>

        <%!-- Product Types Grid --%>
        <div class="grid grid-cols-1 md:grid-cols-2 gap-6 mb-8">
          <%!-- Physical Products --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <h2 class="card-title">
                <.icon name="hero-truck" class="w-6 h-6" /> {gettext("Physical Products")}
              </h2>
              <p class="text-4xl font-bold text-primary">{@stats.physical_products}</p>
              <p class="text-base-content/70">{gettext("Products requiring shipping")}</p>
            </div>
          </div>

          <%!-- Digital Products --%>
          <div class="card bg-base-100 shadow-xl">
            <div class="card-body">
              <h2 class="card-title">
                <.icon name="hero-arrow-down-tray" class="w-6 h-6" /> {gettext("Digital Products")}
              </h2>
              <p class="text-4xl font-bold text-secondary">{@stats.digital_products}</p>
              <p class="text-base-content/70">{gettext("No shipping; files are sent by you")}</p>
            </div>
          </div>
        </div>

        <%!-- Quick Actions --%>
        <div class="card bg-base-100 shadow-xl">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">{gettext("Quick Actions")}</h2>
            <div class="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-4">
              <.link
                navigate={Routes.path("/admin/shop/products")}
                class="btn btn-outline btn-lg justify-start"
              >
                <.icon name="hero-cube" class="w-5 h-5 mr-2" /> {gettext("Products")}
              </.link>

              <.link
                navigate={Routes.path("/admin/shop/categories")}
                class="btn btn-outline btn-lg justify-start"
              >
                <.icon name="hero-folder" class="w-5 h-5 mr-2" /> {gettext("Categories")}
              </.link>

              <.link
                navigate={Routes.path("/admin/shop/carts")}
                class="btn btn-outline btn-lg justify-start"
              >
                <.icon name="hero-shopping-cart" class="w-5 h-5 mr-2" /> {gettext("Carts")}
              </.link>

              <.link
                navigate={Routes.path("/admin/shop/imports")}
                class="btn btn-outline btn-lg justify-start"
              >
                <.icon name="hero-cloud-arrow-up" class="w-5 h-5 mr-2" /> {gettext("CSV Import")}
              </.link>

              <.link
                navigate={Routes.path("/admin/shop/settings")}
                class="btn btn-outline btn-lg justify-start"
              >
                <.icon name="hero-cog-6-tooth" class="w-5 h-5 mr-2" /> {gettext("Settings")}
              </.link>
            </div>
          </div>
        </div>
      </div>
    """
  end
end
