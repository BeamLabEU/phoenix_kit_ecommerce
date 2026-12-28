defmodule PhoenixKitEcommerce.Web.BuyerShipmentsTest do
  @moduledoc """
  What the buyer sees of an order's shipments: the carrier, the tracking number
  and the link on the account's order page and the confirmation page, only once
  the carrier has the shipment, the link only when it is a web address; the
  order's label following the shipment; the order list reading the shipments of
  a page in one query.
  """

  # Changes the application env (provider registry).
  use PhoenixKitEcommerce.LiveCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKitEcommerce.{OrderFixtures, Shipment}
  alias PhoenixKitEcommerce.Test.Repo
  alias PhoenixKitEcommerce.Test.Shipping.{NoCancelProvider, StubProvider}

  setup %{conn: conn} do
    previous = Application.get_env(:phoenix_kit_ecommerce, :shipping_providers)

    Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, [
      StubProvider,
      NoCancelProvider
    ])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit_ecommerce, :shipping_providers, previous),
        else: Application.delete_env(:phoenix_kit_ecommerce, :shipping_providers)
    end)

    Settings.update_boolean_setting_with_module("billing_enabled", true, "billing")
    order = OrderFixtures.order!(%{"status" => "paid"})

    {:ok, conn: put_test_scope(conn, fake_scope(user_uuid: order.user_uuid)), order: order}
  end

  defp shipment!(order, attrs) do
    Repo.insert!(
      struct(
        Shipment,
        Map.merge(
          %{
            order_uuid: order.uuid,
            provider: "stub",
            service: "branch",
            tracking_number: "CC#{System.unique_integer([:positive])}EE",
            tracking_url: "https://track.example.com/parcel"
          },
          attrs
        )
      )
    )
  end

  # The checkout records the option on every online order it places.
  defp online_option! do
    with nil <- PhoenixKitBilling.get_payment_option_by_code("stripe") do
      {:ok, option} =
        PhoenixKitBilling.create_payment_option(%{
          "name" => "Stripe",
          "code" => "stripe",
          "type" => "online",
          "provider" => "stripe",
          "requires_billing_profile" => false
        })

      option
    end
  end

  defp another_order!(order) do
    {:ok, another} =
      PhoenixKitBilling.create_order(Auth.get_user(order.user_uuid), %{
        "status" => "paid",
        "currency" => "EUR",
        "total" => Decimal.new("10.00"),
        "billing_snapshot" => %{"email" => "buyer@example.com"},
        "metadata" => %{"source" => "shop_checkout"}
      })

    another
  end

  describe "the account's order page" do
    # Regression: nothing on My Orders linked the confirmation page, the only
    # place that (re)starts an online payment, so a buyer who closed the
    # provider's tab could not pay.
    # Regression: dates were "%B %d, %Y at %H:%M", English month names and
    # an English "at" on every locale.
    test "dates the order numerically, in no particular language", %{conn: conn, order: order} do
      {:ok, _view, html} = live(conn, "/dashboard/orders/#{order.uuid}")

      assert html =~ Calendar.strftime(order.inserted_at, "%Y-%m-%d %H:%M")
      refute html =~ Calendar.strftime(order.inserted_at, "%B")
    end

    test "offers Pay now for an unpaid online order, and not once it is paid", %{
      conn: conn,
      order: paid
    } do
      {:ok, view, _html} = live(conn, "/dashboard/orders/#{paid.uuid}")
      refute has_element?(view, "#order-pay-now")

      {:ok, unpaid} =
        PhoenixKitBilling.create_order(Auth.get_user(paid.user_uuid), %{
          "status" => "pending",
          "currency" => "EUR",
          "total" => Decimal.new("10.00"),
          "billing_snapshot" => %{"email" => "buyer@example.com"},
          "metadata" => %{"source" => "shop_checkout", "payment_option_type" => "online"},
          "payment_option_uuid" => online_option!().uuid
        })

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{unpaid.uuid}")
      assert has_element?(view, "#order-pay-now[href$='/checkout/complete/#{unpaid.uuid}']")
    end

    test "shows no shipment before the carrier has it", %{conn: conn, order: order} do
      for status <- ~w(creating unknown failed) do
        Repo.delete_all(Shipment)
        shipment!(order, %{status: status})

        {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

        refute has_element?(view, "#order-shipments"), status
        assert has_element?(view, "#order-status-badge", "Paid")
      end
    end

    test "shows the carrier, the number and the link once it is created", %{
      conn: conn,
      order: order
    } do
      shipment = shipment!(order, %{status: "created", carrier_label: "Omniva"})

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

      assert has_element?(view, "#order-shipment-#{shipment.uuid}", "Omniva")
      assert has_element?(view, "#order-shipment-#{shipment.uuid}", shipment.tracking_number)

      assert has_element?(
               view,
               "#order-shipment-#{shipment.uuid}-tracking[href='https://track.example.com/parcel']"
             )
    end

    test "never renders a link that is not a web address", %{conn: conn, order: order} do
      shipment = shipment!(order, %{status: "in_transit", tracking_url: "javascript:alert(1)"})

      {:ok, view, html} = live(conn, "/dashboard/orders/#{order.uuid}")

      assert has_element?(view, "#order-shipment-#{shipment.uuid}", shipment.tracking_number)
      refute has_element?(view, "#order-shipment-#{shipment.uuid}-tracking")
      refute html =~ "javascript:"
    end

    test "the order's label follows the shipment", %{conn: conn, order: order} do
      shipment = shipment!(order, %{status: "created"})

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")
      assert has_element?(view, "#order-status-badge", "Paid")

      for {status, label} <- [{"in_transit", "Shipped"}, {"delivered", "Delivered"}] do
        Repo.update_all(from(s in Shipment, where: s.uuid == ^shipment.uuid),
          set: [status: status]
        )

        {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")
        assert has_element?(view, "#order-status-badge", label), status
        assert has_element?(view, "#order-summary-status", label), status
      end
    end

    test "a carrier that does not track counts as shipped once it has the parcel", %{
      conn: conn,
      order: order
    } do
      shipment!(order, %{status: "created", provider: "nocancel"})

      {:ok, view, _html} = live(conn, "/dashboard/orders/#{order.uuid}")

      assert has_element?(view, "#order-status-badge", "Shipped")
    end
  end

  describe "the confirmation page" do
    test "shows the shipment and the label that follows it", %{conn: conn, order: order} do
      shipment = shipment!(order, %{status: "ready_for_pickup"})

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-shipment-#{shipment.uuid}", shipment.tracking_number)
      assert has_element?(view, "#order-shipment-#{shipment.uuid}-tracking")
      assert has_element?(view, "#order-status-badge", "Shipped")
    end

    test "the badge's colour follows the label, not a fixed warning", %{
      conn: conn,
      order: order
    } do
      shipment!(order, %{status: "delivered"})

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-status-badge.badge-success", "Delivered")
      refute has_element?(view, "#order-status-badge.badge-warning")
    end

    test "a blank tracking number renders no label", %{conn: conn, order: order} do
      shipment = shipment!(order, %{status: "created", tracking_number: "  "})

      {:ok, view, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert has_element?(view, "#order-shipment-#{shipment.uuid}")
      refute has_element?(view, "#order-shipment-#{shipment.uuid}", "Tracking number")
    end
  end

  describe "the account's order list" do
    test "the status filter matches the label the buyer reads", %{conn: conn, order: order} do
      shipped = another_order!(order)
      shipment!(shipped, %{status: "in_transit"})

      {:ok, view, _html} = live(conn, "/dashboard/orders?status=shipped")
      assert has_element?(view, "#order-status-#{shipped.uuid}", "Shipped")
      refute has_element?(view, "#order-status-#{order.uuid}")

      {:ok, view, _html} = live(conn, "/dashboard/orders?status=paid")
      assert has_element?(view, "#order-status-#{order.uuid}", "Paid")
      refute has_element?(view, "#order-status-#{shipped.uuid}")
    end

    test "labels each order by its shipment, reading the shipments in one query", %{
      conn: conn,
      order: order
    } do
      shipped = another_order!(order)
      delivered = another_order!(order)
      shipment!(shipped, %{status: "in_transit"})
      shipment!(delivered, %{status: "delivered"})

      test = self()
      id = {__MODULE__, make_ref()}

      :telemetry.attach(
        id,
        [:phoenix_kit_ecommerce, :test, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if meta.source == "phoenix_kit_shop_shipments", do: send(test, {:shipments_query, meta})
        end,
        nil
      )

      try do
        {:ok, view, _html} = live(conn, "/dashboard/orders")

        assert has_element?(view, "#order-status-#{order.uuid}", "Paid")
        assert has_element?(view, "#order-status-#{shipped.uuid}", "Shipped")
        assert has_element?(view, "#order-status-#{delivered.uuid}", "Delivered")
      after
        :telemetry.detach(id)
      end

      # The disconnected render and the connected mount read the list once each,
      # only the columns the labels and the carrier line need (not the events).
      assert_received {:shipments_query, first}
      assert_received {:shipments_query, _}
      refute_received {:shipments_query, _}
      refute first.query =~ "events"
    end

    test "shows each order's carrier and tracking link, outside the order's link", %{
      conn: conn,
      order: order
    } do
      shipped = another_order!(order)
      shipment = shipment!(shipped, %{status: "in_transit", carrier_label: "Omniva"})

      {:ok, view, _html} = live(conn, "/dashboard/orders")

      assert has_element?(view, "#order-list-shipment-#{shipped.uuid}", "Omniva")
      assert has_element?(view, "#order-list-shipment-#{shipped.uuid}", shipment.tracking_number)

      assert has_element?(
               view,
               "#order-list-shipment-#{shipped.uuid}-tracking[href='https://track.example.com/parcel']"
             )

      # A link may not sit inside the card's own link.
      refute has_element?(view, "a #order-list-shipment-#{shipped.uuid}-tracking")
      refute has_element?(view, "#order-list-shipment-#{order.uuid}")
    end

    test "shows the newest of an order's shipments, and no blank tracking number", %{
      conn: conn,
      order: order
    } do
      shipment!(order, %{
        status: "returned",
        carrier_label: "Omniva",
        tracking_url: "https://track.example.com/old",
        inserted_at: ~U[2026-01-01 10:00:00Z]
      })

      shipment!(order, %{
        status: "in_transit",
        carrier_label: "DPD",
        tracking_number: "  ",
        tracking_url: "https://track.example.com/new",
        inserted_at: ~U[2026-01-02 10:00:00Z]
      })

      # Inserted last, and still the oldest: the order is by the date.
      shipment!(order, %{
        status: "returned",
        carrier_label: "Itella",
        tracking_url: "https://track.example.com/oldest",
        inserted_at: ~U[2025-12-31 10:00:00Z]
      })

      {:ok, view, _html} = live(conn, "/dashboard/orders")

      assert has_element?(view, "#order-list-shipment-#{order.uuid}", "DPD")
      refute has_element?(view, "#order-list-shipment-#{order.uuid}", "Omniva")
      refute has_element?(view, "#order-list-shipment-#{order.uuid}", "Itella")

      assert has_element?(
               view,
               "#order-list-shipment-#{order.uuid}-tracking[href='https://track.example.com/new']"
             )

      refute has_element?(view, "#order-list-shipment-#{order.uuid} .font-mono")
    end

    test "never renders a tracking link that is not a web address", %{conn: conn, order: order} do
      shipment!(order, %{status: "created", tracking_url: "javascript:alert(1)"})

      {:ok, view, html} = live(conn, "/dashboard/orders")

      assert has_element?(view, "#order-list-shipment-#{order.uuid}")
      refute has_element?(view, "#order-list-shipment-#{order.uuid}-tracking")
      refute html =~ "javascript:"
    end

    test "the status filter offers the statuses an order can show", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/orders")

      for status <- ~w(pending confirmed paid shipped delivered cancelled refunded),
          do: assert(has_element?(view, "#shop-orders-filter option[value='#{status}']"))

      for status <- ~w(processing completed),
          do: refute(has_element?(view, "#shop-orders-filter option[value='#{status}']"))
    end
  end
end
