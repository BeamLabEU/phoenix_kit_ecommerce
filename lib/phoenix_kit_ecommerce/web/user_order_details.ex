defmodule PhoenixKitEcommerce.Web.UserOrderDetails do
  @moduledoc """
  LiveView for displaying order details to the order owner.

  Users can view their own orders with full details including:
  - Order items and totals
  - Billing information
  - Order status, `shipped` / `delivered` once a shipment says so
  - Its shipments: carrier, tracking number and tracking link

  Security:
  - Users can only view their own orders (user_uuid check)
  """
  use PhoenixKitEcommerce.Web, :live_view

  import PhoenixKitWeb.Components.Core.EmptyState, only: [empty_state: 1]

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.NamePrefix
  alias PhoenixKitEcommerce.OnlinePayment
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Shipments
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.Helpers, as: ShopHelpers
  alias PhoenixKitEcommerce.Web.StatusLabels
  alias PhoenixKitEcommerce.Web.UserOrders

  import PhoenixKitEcommerce.Web.Helpers,
    only: [format_price: 2, profile_display_name: 1, profile_address: 1, profile_email: 1]

  @impl true
  def mount(%{"uuid" => uuid}, _session, socket) do
    # Point the module Gettext at a locale its catalogues contain — see
    # Helpers.put_content_locale/1. Without it this page renders English
    # while its siblings translate.
    _ = ShopHelpers.put_content_locale_from(socket)

    if Billing.enabled?() do
      mount_with_billing(uuid, socket)
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: ShopHelpers.page_path(socket.assigns, "/dashboard"))}
    end
  end

  defp mount_with_billing(uuid, socket) do
    current_user = socket.assigns[:phoenix_kit_current_user]

    case Billing.get_order_by_uuid(uuid) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Order not found"))
         |> push_navigate(to: ShopHelpers.page_path(socket.assigns, "/dashboard/orders"))}

      order ->
        cond do
          order.user_uuid != current_user.uuid ->
            {:ok,
             socket
             |> put_flash(:error, gettext("Access denied"))
             |> push_navigate(to: ShopHelpers.page_path(socket.assigns, "/dashboard/orders"))}

          # A draft (still being prepared) or trashed order is not shown to
          # the buyer, the same as on My Orders.
          UserOrders.hidden_from_buyer?(order) ->
            {:ok,
             socket
             |> put_flash(:error, gettext("Order not found"))
             |> push_navigate(to: ShopHelpers.page_path(socket.assigns, "/dashboard/orders"))}

          true ->
            {:ok, setup_order_assigns(socket, order, current_user)}
        end
    end
  end

  defp setup_order_assigns(socket, order, current_user) do
    currency = Shop.currency_for_code(order.currency)
    billing_profile = get_billing_profile(order)
    shipments = Map.get(Shipments.buyer_shipments([order.uuid]), order.uuid, [])
    awaiting? = OnlinePayment.awaiting?(order)
    payable? = awaiting? and OnlinePayment.order_checkout_supported?(order)

    socket
    |> assign(:page_title, gettext("Order %{number}", number: order.order_number))
    |> assign(:order, order)
    |> assign(:shipments, shipments)
    |> assign(:display_status, Shipments.buyer_order_status(order, shipments))
    |> assign(:pay_now?, payable?)
    |> assign(:online_payment_unavailable?, awaiting? and not payable?)
    |> assign(:current_user, current_user)
    |> assign(:currency, currency)
    |> assign(:billing_profile, billing_profile)
  end

  # Snapshot first - see Helpers.order_billing_identity/1. This page had no
  # snapshot fallback at all, so a deleted profile rendered nothing.
  defp get_billing_profile(order) do
    ShopHelpers.order_billing_identity(order) || live_billing_profile(order)
  end

  defp live_billing_profile(%{billing_profile_uuid: nil}), do: nil
  defp live_billing_profile(%{billing_profile_uuid: uuid}), do: Billing.get_billing_profile(uuid)

  @impl true
  def handle_params(_params, uri, socket) do
    {:noreply, assign(socket, :url_path, URI.parse(uri).path)}
  end

  # This page takes no events; one pushed at it anyway is ignored.
  @impl true
  def handle_event(event, _params, socket), do: ShopHelpers.ignore_event(event, socket)

  # View helpers

  # Numeric, like the admin pages: `%B` and a literal "at" are English
  # whatever the page locale.
  defp format_date(nil), do: "-"

  defp format_date(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  end

  defp format_date(%NaiveDateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  end

  defp items_count(nil), do: 0
  defp items_count([]), do: 0

  defp items_count(items) do
    items
    |> Enum.filter(&(&1["type"] != "shipping"))
    |> length()
  end
end
