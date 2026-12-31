defmodule PhoenixKitEcommerce.Web.UserOrders do
  @moduledoc """
  LiveView for displaying user's shop orders.

  Users can view only their own orders with status filtering and pagination.
  This is the user-facing order portal, using the dashboard layout. An order's
  label follows its shipment (`Shipments.buyer_order_status/2`), and so does the
  status filter; the shipments of the account's orders are read in one query.
  """
  use PhoenixKitEcommerce.Web, :live_view

  import PhoenixKitWeb.Components.Core.EmptyState
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Shipments
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Web.StatusLabels

  @impl true
  def mount(_params, _session, socket) do
    # Point the module Gettext at a locale its catalogues contain — see
    # Helpers.put_content_locale/1. Without it this page renders English
    # while its siblings translate.
    _ = Helpers.put_content_locale_from(socket)

    if Billing.enabled?() do
      current_user = socket.assigns[:phoenix_kit_current_user]

      socket =
        socket
        |> assign(:page_title, gettext("My Orders"))
        |> assign(:current_user, current_user)
        |> assign(:orders, [])
        |> assign(:display_statuses, %{})
        |> assign(:total_count, 0)
        |> assign(:loading, true)
        |> assign_filter_defaults()
        |> assign_pagination_defaults()

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("Billing module is not enabled"))
       |> push_navigate(to: Helpers.page_path(socket.assigns, "/dashboard"))}
    end
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket =
      socket
      |> assign(:url_path, URI.parse(uri).path)
      |> apply_params(params)
      |> load_user_orders()

    {:noreply, assign(socket, :loading, false)}
  end

  @impl true
  def handle_event("filter", params, socket) do
    filter_params = %{}

    filter_params =
      case Map.get(params, "filters") do
        %{"status" => status} when status != "" ->
          Map.put(filter_params, "status", status)

        _ ->
          filter_params
      end

    {:noreply,
     push_patch(socket,
       to: Helpers.page_path(socket.assigns, "/dashboard/orders", filter_params)
     )}
  end

  @impl true
  def handle_event("clear_filters", _params, socket) do
    {:noreply, push_patch(socket, to: Helpers.page_path(socket.assigns, "/dashboard/orders"))}
  end

  @impl true
  def handle_event("change_page", %{"page" => page}, socket) do
    page = Helpers.parse_page(page)
    current_params = build_current_params(socket)
    params = Map.put(current_params, "page", page)

    {:noreply,
     push_patch(socket,
       to: Helpers.page_path(socket.assigns, "/dashboard/orders", params)
     )}
  end

  # Last, so it shadows nothing: an event this page does not know, or a
  # known one whose payload is not the shape its clause takes.
  def handle_event(event, _params, socket), do: Helpers.ignore_event(event, socket)

  # Private functions

  # The statuses a buyer's order can show (`Shipments.buyer_order_status/2`):
  # billing's own, less `draft`, with shipped and delivered after paid.
  @status_options ~w(pending confirmed paid shipped delivered cancelled refunded)

  defp assign_filter_defaults(socket) do
    socket
    |> assign(:status_filter, nil)
    |> assign(:status_options, @status_options)
  end

  defp assign_pagination_defaults(socket) do
    socket
    |> assign(:page, 1)
    |> assign(:per_page, 20)
    |> assign(:total_pages, 1)
  end

  defp apply_params(socket, params) do
    page = Helpers.parse_page(Map.get(params, "page"))
    status = Map.get(params, "status")

    socket
    |> assign(:page, page)
    |> assign(:status_filter, status)
  end

  @doc false
  # Drafts and trashed orders stay off the buyer's pages (also used by the
  # order details page, so a saved draft URL does not open it either).
  def hidden_from_buyer?(%{status: "draft"}), do: true
  def hidden_from_buyer?(%{trashed_at: %DateTime{}}), do: true
  def hidden_from_buyer?(_order), do: false

  defp load_user_orders(socket) do
    user_uuid = socket.assigns.current_user.uuid

    # The status filter matches the label the buyer reads, which follows the
    # orders' shipments: it is applied here, not by billing's own filter.
    # A draft is an order an admin is still preparing, and a trashed one is
    # gone from the admin side too: neither is the buyer's to see. Billing's
    # `list_user_orders/3` already leaves the trash out by default; the check
    # stays because `hidden_from_buyer?/1` also guards the single-order page,
    # which loads an order by its id.
    orders =
      user_uuid
      |> Billing.list_user_orders(%{})
      |> Enum.reject(&hidden_from_buyer?/1)

    # What `buyer_order_status/2` reads, and the newest shipment's carrier and
    # tracking for the order's card.
    shipments =
      orders
      |> Enum.map(& &1.uuid)
      |> Shipments.buyer_shipments(
        fields: [:status, :provider, :carrier_label, :tracking_number, :tracking_url]
      )

    display_statuses =
      Map.new(orders, fn order ->
        {order.uuid, Shipments.buyer_order_status(order, Map.get(shipments, order.uuid, []))}
      end)

    all_orders =
      case socket.assigns.status_filter do
        nil -> orders
        status -> Enum.filter(orders, &(display_statuses[&1.uuid] == status))
      end

    total_count = length(all_orders)

    # Apply pagination manually
    per_page = socket.assigns.per_page
    total_pages = max(1, ceil(total_count / per_page))

    # Clamp to the last real page. An out-of-range `?page=` used to render
    # the "no orders yet" empty state to a customer who HAS orders, with no
    # pagination control pointing back.
    page = socket.assigns.page |> min(total_pages) |> max(1)

    orders = all_orders |> Enum.drop((page - 1) * per_page) |> Enum.take(per_page)

    socket
    |> assign(:orders, orders)
    |> assign(:display_statuses, display_statuses)
    |> assign(:shipments, shipments)
    |> assign(:total_count, total_count)
    |> assign(:total_pages, total_pages)
    |> assign(:page, page)
  end

  defp build_current_params(socket) do
    params = %{}

    if socket.assigns.status_filter,
      do: Map.put(params, "status", socket.assigns.status_filter),
      else: params
  end

  # View helpers

  # The order's status as the buyer reads it, from the page's shipments.
  defp display_status(statuses, order), do: Map.get(statuses, order.uuid, order.status)

  # The order's newest shipment the buyer is shown, or nil.
  defp newest_shipment(shipments, order) do
    case Map.get(shipments, order.uuid) do
      [newest | _] -> newest
      _none -> nil
    end
  end

  defp tracking_number(%{tracking_number: number}) when is_binary(number) do
    case String.trim(number) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp tracking_number(_shipment), do: nil

  # Numeric, like the admin pages: `%B` and a literal "at" are English
  # whatever the page locale.
  defp format_date(nil), do: "-"

  defp format_date(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d")
  end

  defp format_date(%NaiveDateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d")
  end

  defp format_price(amount, currency), do: Helpers.format_price(amount, currency)

  defp items_count(nil), do: 0
  defp items_count([]), do: 0

  defp items_count(items) do
    items
    |> Enum.filter(&(&1["type"] != "shipping"))
    |> length()
  end
end
