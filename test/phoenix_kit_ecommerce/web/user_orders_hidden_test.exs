defmodule PhoenixKitEcommerce.Web.UserOrdersHiddenTest do
  @moduledoc """
  A draft order is one an admin is still preparing, and a trashed order is
  gone from the admin side: the buyer's My Orders list leaves both out, and
  their details page answers as for an unknown order.
  """
  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Test.Repo

  defp order!(user_uuid) do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Hidden Probe"},
        "slug" => %{"en" => "hidden-probe-#{System.unique_integer([:positive])}"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, cart} = Shop.create_cart(session_id: "hidden-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    {:ok, order} =
      Shop.convert_cart_to_order(cart,
        billing_data: complete_billing("EE", "hidden"),
        user_uuid: user_uuid
      )

    order
  end

  setup %{conn: conn} do
    Settings.update_boolean_setting_with_module("billing_enabled", true, "billing")
    user = PhoenixKitEcommerce.DataCase.fixture_user()
    pending = order!(user.uuid)
    draft = order!(user.uuid) |> Ecto.Changeset.change(status: "draft") |> Repo.update!()

    trashed =
      order!(user.uuid)
      |> Ecto.Changeset.change(trashed_at: DateTime.utc_now() |> DateTime.truncate(:second))
      |> Repo.update!()

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: user.uuid)),
     pending: pending,
     draft: draft,
     trashed: trashed}
  end

  test "My Orders lists neither drafts nor trashed orders", ctx do
    {:ok, _view, html} = live(ctx.conn, "/dashboard/orders")

    assert html =~ ctx.pending.order_number
    refute html =~ ctx.draft.order_number
    refute html =~ ctx.trashed.order_number
  end

  test "a draft order's details page is refused like an unknown order", ctx do
    assert {:error, {:live_redirect, %{flash: flash}}} =
             live(ctx.conn, "/dashboard/orders/#{ctx.draft.uuid}")

    assert flash["error"] == "Order not found"
  end

  test "the buyer's own pending order still opens", ctx do
    assert {:ok, _view, html} = live(ctx.conn, "/dashboard/orders/#{ctx.pending.uuid}")
    assert html =~ ctx.pending.order_number
  end
end
