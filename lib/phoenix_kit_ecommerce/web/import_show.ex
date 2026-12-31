defmodule PhoenixKitEcommerce.Web.ImportShow do
  @moduledoc """
  LiveView for displaying import details.

  Shows:
  - Import metadata (filename, user, dates)
  - Statistics summary (imported/updated/skipped/errors)
  - List of imported products with links to edit
  - Error details (if any)
  """
  use PhoenixKitEcommerce.Web, :live_view

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Translations
  alias PhoenixKitEcommerce.Web.Authz
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Web.StatusLabels
  import PhoenixKitEcommerce.Web.Helpers, only: [format_price: 2]

  @impl true
  # The page needs `shop.run_imports`, not just the base key: core's tab mapping
  # refuses it too where the page has a tab, but the check does not rely on it.
  def mount(params, session, socket) do
    Authz.authorize_mount(socket, :run_imports, fn -> do_mount(params, session, socket) end)
  end

  defp do_mount(%{"uuid" => uuid}, _session, socket) do
    case Shop.get_import_log(uuid, preload: [:user]) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Import not found"))
         |> push_navigate(to: Routes.path("/admin/shop/imports"))}

      import_log ->
        products = load_products(import_log.product_uuids || [])

        socket =
          socket
          |> assign_shop_trail(import_log.filename, [imports_crumb()])
          |> assign(:import, import_log)
          |> assign(:products, products)

        {:ok, socket}
    end
  end

  @impl true
  def handle_params(_params, uri, socket) do
    {:noreply, assign(socket, :url_path, URI.parse(uri).path)}
  end

  defp load_products([]), do: []

  defp load_products(product_uuids) do
    Shop.list_products_by_ids(product_uuids)
  end

  defp format_datetime(nil), do: "-"

  defp format_datetime(datetime) do
    PhoenixKit.Utils.Date.strftime(datetime, "%b %d, %Y %H:%M")
  end

  defp get_localized(nil), do: "-"
  defp get_localized(value) when is_binary(value), do: value

  defp get_localized(value) when is_map(value) do
    lang = Translations.default_language()
    Map.get(value, lang) || Map.get(value, "en") || Map.values(value) |> List.first() || "-"
  end

  @impl true
  def render(assigns) do
    ~H"""
      <div class="container mx-auto px-4 py-6 max-w-4xl">
        <.admin_page_header back={Routes.path("/admin/shop/imports")} title={gettext("Import Details")}>
          <:actions>
            <span class={[
              "badge",
              case @import.status do
                "pending" -> "badge-warning"
                "processing" -> "badge-info"
                "completed" -> "badge-success"
                "failed" -> "badge-error"
                _ -> "badge-ghost"
              end
            ]}>
              {StatusLabels.import(@import.status)}
            </span>
          </:actions>
        </.admin_page_header>

        <%!-- Metadata card --%>
        <div class="card bg-base-100 shadow mb-6">
          <div class="card-body">
            <h2 class="card-title text-lg mb-4">
              <.icon name="hero-document-text" class="w-5 h-5" /> {gettext("Import Information")}
            </h2>
            <dl class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div>
                <dt class="text-sm text-base-content/60">{gettext("Filename")}</dt>
                <dd class="font-medium">{@import.filename}</dd>
              </div>
              <div>
                <dt class="text-sm text-base-content/60">{gettext("User")}</dt>
                <dd class="font-medium">{if @import.user, do: @import.user.email, else: "-"}</dd>
              </div>
              <div>
                <dt class="text-sm text-base-content/60">{gettext("Started At")}</dt>
                <dd class="font-medium">{format_datetime(@import.started_at)}</dd>
              </div>
              <div>
                <dt class="text-sm text-base-content/60">{gettext("Completed At")}</dt>
                <dd class="font-medium">{format_datetime(@import.completed_at)}</dd>
              </div>
            </dl>
          </div>
        </div>

        <%!-- Statistics --%>
        <div class="grid grid-cols-2 lg:grid-cols-4 gap-4 mb-6">
          <.stat_card
            variant="plain"
            color="success"
            title={gettext("Imported")}
            value={@import.imported_count}
            subtitle={gettext("new products")}
          >
            <:icon><.icon name="hero-plus-circle" class="w-4 h-4" /></:icon>
          </.stat_card>
          <.stat_card
            variant="plain"
            color="info"
            title={gettext("Updated")}
            value={@import.updated_count}
            subtitle={gettext("existing products")}
          >
            <:icon><.icon name="hero-arrow-path" class="w-4 h-4" /></:icon>
          </.stat_card>
          <.stat_card
            variant="plain"
            color="warning"
            title={gettext("Skipped")}
            value={@import.skipped_count}
            subtitle={gettext("filtered out")}
          >
            <:icon><.icon name="hero-minus-circle" class="w-4 h-4" /></:icon>
          </.stat_card>
          <.stat_card
            variant="plain"
            color="error"
            title={gettext("Errors")}
            value={@import.error_count}
            subtitle={gettext("failed rows")}
          >
            <:icon><.icon name="hero-exclamation-circle" class="w-4 h-4" /></:icon>
          </.stat_card>
        </div>

        <%!-- Products list --%>
        <%= if @products != [] do %>
          <div class="card bg-base-100 shadow mb-6">
            <div class="card-body">
              <h2 class="card-title text-lg mb-4">
                <.icon name="hero-cube" class="w-5 h-5" /> {gettext("Imported Products")}
                <span class="badge badge-ghost">{length(@products)}</span>
              </h2>
              <.table_default id="import-products-table" variant="zebra" fit>
                  <.table_default_header>
                    <.table_default_row>
                      <.table_default_header_cell lead>{gettext("Title")}</.table_default_header_cell>
                      <.table_default_header_cell priority={1}>{gettext("Slug")}</.table_default_header_cell>
                      <.table_default_header_cell priority={2}>{gettext("Price")}</.table_default_header_cell>
                      <.table_default_header_cell></.table_default_header_cell>
                    </.table_default_row>
                  </.table_default_header>
                  <.table_default_body>
                    <%= for product <- @products do %>
                      <.table_default_row class="hover">
                        <.table_default_cell lead class="font-medium max-w-[250px] truncate">
                          {get_localized(product.title)}
                        </.table_default_cell>
                        <.table_default_cell class="text-base-content/70 text-sm">
                          {get_localized(product.slug) || "-"}
                        </.table_default_cell>
                        <.table_default_cell>{format_price(product.price, Shop.get_default_currency_code())}</.table_default_cell>
                        <.table_default_cell>
                          <div class="flex gap-1">
                            <.link
                              navigate={Routes.path("/admin/shop/products/#{product.uuid}")}
                              class="btn btn-xs btn-outline btn-info tooltip tooltip-bottom"
                              data-tip={gettext("View")}
                            >
                              <.icon name="hero-eye" class="w-4 h-4 hidden sm:inline" />
                              <span class="sm:hidden whitespace-nowrap">{gettext("View")}</span>
                            </.link>
                            <.link
                              navigate={Helpers.admin_edit_path(:item, product, assigns[:url_path])}
                              class="btn btn-xs btn-outline btn-info tooltip tooltip-bottom"
                              data-tip={gettext("Edit")}
                            >
                              <.icon name="hero-pencil" class="w-4 h-4 hidden sm:inline" />
                              <span class="sm:hidden whitespace-nowrap">{gettext("Edit")}</span>
                            </.link>
                          </div>
                        </.table_default_cell>
                      </.table_default_row>
                    <% end %>
                  </.table_default_body>
                </.table_default>
            </div>
          </div>
        <% else %>
          <div class="alert mb-6">
            <.icon name="hero-information-circle" class="w-6 h-6" />
            <span>
              {gettext(
                "No products tracked for this import. Product tracking was added in a later version."
              )}
            </span>
          </div>
        <% end %>

        <%!-- Errors section (if any) --%>
        <%= if @import.error_count > 0 and @import.error_details != [] do %>
          <div class="card bg-base-100 shadow">
            <div class="card-body">
              <h2 class="card-title text-lg text-error mb-4">
                <.icon name="hero-exclamation-triangle" class="w-5 h-5" /> {gettext("Errors")}
                <span class="badge badge-error">{@import.error_count}</span>
              </h2>
              <div class="overflow-x-auto">
                <.table_default id="import-errors-table" size="sm" fit>
                  <.table_default_header>
                    <.table_default_row>
                      <.table_default_header_cell lead>{gettext("Handle")}</.table_default_header_cell>
                      <.table_default_header_cell priority={1}>{gettext("Error")}</.table_default_header_cell>
                      <.table_default_header_cell priority={2}>{gettext("Time")}</.table_default_header_cell>
                    </.table_default_row>
                  </.table_default_header>
                  <.table_default_body>
                    <%= for error <- Enum.take(@import.error_details, 50) do %>
                      <.table_default_row>
                        <.table_default_cell lead class="font-mono text-sm">{error["handle"]}</.table_default_cell>
                        <.table_default_cell class="text-error text-sm max-w-[300px] truncate">
                          {error["error"]}
                        </.table_default_cell>
                        <.table_default_cell class="text-xs text-base-content/60">
                          {error["timestamp"]}
                        </.table_default_cell>
                      </.table_default_row>
                    <% end %>
                  </.table_default_body>
                </.table_default>
                <%= if length(@import.error_details) > 50 do %>
                  <p class="text-sm text-base-content/60 mt-2">
                    Showing first 50 of {length(@import.error_details)} errors
                  </p>
                <% end %>
              </div>
            </div>
          </div>
        <% end %>
      </div>
    """
  end
end
