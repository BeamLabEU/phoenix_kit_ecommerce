defmodule PhoenixKitEcommerce.OrderStockHandlerTest do
  @moduledoc """
  The write-off of a paid order: billing's order event, one real goods issue
  through `phoenix_kit_warehouse`, and the keeper told when stock falls short.
  `async: false`: flips the process-wide `shop_product_source` key.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  @moduletag :catalogue
  @moduletag :warehouse

  @compile {:no_warn_undefined,
            [
              PhoenixKitWarehouse.GoodsIssues,
              PhoenixKitWarehouse.GoodsReceipts,
              PhoenixKitWarehouse.MinStockSettings
            ]}

  import Ecto.Query, only: [from: 2]
  import PhoenixKitEcommerce.SearchFixtures, only: [catalogue_item!: 2, catalogue_source!: 0]
  import PhoenixKitEcommerce.StockFixtures

  alias PhoenixKit.Users.Permissions
  alias PhoenixKit.Users.Roles
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.OrderEvents
  alias PhoenixKitBilling.Workers.OrderEventWorker
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OrderStockHandler, as: Handler
  alias PhoenixKitEcommerce.ProductSource.Catalogue, as: CatalogueSource
  alias PhoenixKitEcommerce.StockTracking
  alias PhoenixKitWarehouse.GoodsIssues
  alias PhoenixKitWarehouse.GoodsReceipts
  alias PhoenixKitWarehouse.MinStockSettings

  @action "shop.order_stock_short"
  @refund_action "shop.order_refunded_stock"
  @low_action "shop.stock_low"

  setup do
    catalogue = catalogue_source!()
    location = track_stock!()

    vase = catalogue_item!(catalogue, "Vase")
    plate = catalogue_item!(catalogue, "Plate")
    put_stock!(vase.uuid, 5)
    put_stock!(plate.uuid, 5)

    %{location: location, vase: vase, plate: plate, user: fixture_user()}
  end

  defp product_line(item, quantity, extra \\ %{}) do
    Map.merge(
      %{
        "type" => "product",
        "name" => item.name,
        "sku" => "SKU",
        "quantity" => quantity,
        "catalogue_item_uuid" => item.uuid,
        "requires_shipping" => true,
        "unit_price" => "10.00",
        "total" => "10.00"
      },
      extra
    )
  end

  defp paid_order(user, lines, metadata \\ %{"source" => "shop_checkout"}) do
    {:ok, order} =
      Billing.create_order(user, %{
        "total" => Decimal.new("10.00"),
        "currency" => "USD",
        "status" => "confirmed",
        "billing_snapshot" => %{"email" => user.email},
        "line_items" => lines,
        "metadata" => metadata
      })

    {:ok, paid} = Billing.mark_order_paid(order)
    paid
  end

  defp issues, do: GoodsIssues.list_goods_issues()

  defp event_job(order) do
    worker = inspect(OrderEventWorker)

    Repo.all(from(j in Oban.Job, where: j.worker == ^worker))
    |> Enum.find(
      &(&1.args["order_uuid"] == order.uuid and &1.args["handler"] == inspect(Handler))
    )
  end

  test "billing finds the handler through the module" do
    assert Handler in OrderEvents.handlers()
  end

  describe "a paid shop order" do
    test "the event billing queued takes the goods out of stock", %{user: user, vase: vase} do
      order = paid_order(user, [product_line(vase, 2)])

      assert :ok = OrderEventWorker.perform(event_job(order))

      assert Decimal.equal?(on_hand(vase.uuid), 3)
    end

    test "is one posted sale that names the order", ctx do
      order = paid_order(ctx.user, [product_line(ctx.vase, 2), product_line(ctx.plate, 1)])

      assert :ok = Handler.handle_order_event(:paid, order)

      assert [issue] = issues()
      assert issue.status == "posted"
      assert issue.reason == "sale"
      assert issue.external_ref == order.order_number
      assert issue.location_uuid == ctx.location
      assert issue.performed_by_uuid == nil
      assert issue.source_refs == [%{"type" => "shop_order", "uuid" => order.uuid}]

      assert [%{"item_uuid" => _, "issued_quantity" => "2"}, %{"issued_quantity" => "1"}] =
               Enum.sort_by(issue.lines, & &1["name"], :desc)
    end

    test "two lines of one item are one line of the issue", %{user: user, vase: vase} do
      lines = [product_line(vase, 2), product_line(vase, 1, %{"selected_specs" => %{"c" => "r"}})]

      assert :ok = Handler.handle_order_event(:paid, paid_order(user, lines))

      assert [%{lines: [%{"issued_quantity" => "3"}]}] = issues()
      assert Decimal.equal?(on_hand(vase.uuid), 2)
    end

    test "a second delivery changes nothing", %{user: user, vase: vase} do
      order = paid_order(user, [product_line(vase, 2)])

      assert :ok = Handler.handle_order_event(:paid, order)
      assert :ok = Handler.handle_order_event(:paid, order)

      assert [_one] = issues()
      assert Decimal.equal?(on_hand(vase.uuid), 3)
    end

    test "leaves out what is not goods", %{user: user, vase: vase, plate: plate} do
      order =
        paid_order(user, [
          product_line(vase, 1),
          product_line(plate, 1, %{"requires_shipping" => false}),
          %{"type" => "product", "name" => "Legacy", "quantity" => 1, "unit_price" => "1.00"},
          %{"type" => "shipping", "name" => "Post", "quantity" => 1, "unit_price" => "1.00"}
        ])

      assert :ok = Handler.handle_order_event(:paid, order)

      assert [%{lines: [%{"name" => "Vase"}]}] = issues()
      assert Decimal.equal?(on_hand(plate.uuid), 5)
    end

    test "a line stored without the shipping flag counts as goods", %{user: user, vase: vase} do
      line = vase |> product_line(1) |> Map.delete("requires_shipping")

      assert :ok = Handler.handle_order_event(:paid, paid_order(user, [line]))

      assert Decimal.equal?(on_hand(vase.uuid), 4)
    end

    test "with no goods posts nothing", %{user: user} do
      line = %{"type" => "product", "name" => "Legacy", "quantity" => 1, "unit_price" => "1.00"}

      assert :ok = Handler.handle_order_event(:paid, paid_order(user, [line]))

      assert issues() == []
    end
  end

  describe "a line the stock does not cover" do
    setup ctx do
      keeper = keeper!()
      put_stock!(ctx.vase.uuid, 1)
      order = paid_order(ctx.user, [product_line(ctx.vase, 2), product_line(ctx.plate, 1)])

      %{keeper: keeper, order: order}
    end

    test "posts nothing, ends the job and tells the keeper", ctx do
      assert :ok = Handler.handle_order_event(:paid, ctx.order)

      assert issues() == []
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 1)
      assert Decimal.equal?(on_hand(ctx.plate.uuid), 5)
      assert Billing.get_order(ctx.order.uuid).status == "paid"

      assert [text | _] = notification_texts_for_action(@action)
      assert text =~ ctx.order.order_number
      assert text =~ "Vase (needs 2, 1 on hand)"
    end

    test "sends the keeper to the goods issues", %{keeper: keeper, order: order} do
      assert :ok = Handler.handle_order_event(:paid, order)

      assert [link] =
               Repo.all(
                 from(n in "phoenix_kit_notifications",
                   where: n.recipient_uuid == type(^keeper.uuid, Ecto.UUID),
                   select: n.metadata
                 )
               )
               |> Enum.map(& &1["notification_link"])

      assert link == Routes.path("/admin/warehouse/goods-issues")
    end

    test "a second delivery tells nobody twice", ctx do
      assert :ok = Handler.handle_order_event(:paid, ctx.order)
      once = count_notifications(@action)
      assert once > 0

      assert :ok = Handler.handle_order_event(:paid, ctx.order)

      assert count_notifications(@action) == once
    end

    test "the mark is no edit of the order", %{order: order} do
      before = Billing.get_order(order.uuid)

      assert :ok = Handler.handle_order_event(:paid, order)

      after_mark = Billing.get_order(order.uuid)
      assert after_mark.metadata["_shop_stock_short"] == true
      assert after_mark.updated_at == before.updated_at
      assert Billing.Order.revision(after_mark) == Billing.Order.revision(before)
    end

    test "stock that arrived before a redelivery is written off", ctx do
      assert :ok = Handler.handle_order_event(:paid, ctx.order)
      put_stock!(ctx.vase.uuid, 2)

      assert :ok = Handler.handle_order_event(:paid, ctx.order)

      assert [%{status: "posted"}] = issues()
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 0)
    end
  end

  describe "nothing is written off" do
    test "for an order the shop did not place", %{user: user, vase: vase} do
      order = paid_order(user, [product_line(vase, 1)], %{})

      assert :ok = Handler.handle_order_event(:paid, order)

      assert issues() == []
    end

    test "while tracking is off", %{user: user, vase: vase} do
      {:ok, false} = StockTracking.set_enabled(false)

      assert :ok = Handler.handle_order_event(:paid, paid_order(user, [product_line(vase, 1)]))

      assert issues() == []
    end

    test "for a :paid that arrives after the refund", %{user: user, vase: vase} do
      order = paid_order(user, [product_line(vase, 1)])
      {:ok, refunded} = Billing.mark_order_refunded(order)

      assert :ok = Handler.handle_order_event(:paid, refunded)

      assert issues() == []
    end

    test "on a cancellation", ctx do
      order = paid_order(ctx.user, [product_line(ctx.vase, 1)])

      assert :ok = Handler.handle_order_event(:cancelled, order)

      assert issues() == []
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 5)
    end
  end

  describe "a refunded order whose goods were written off" do
    setup ctx do
      keeper = keeper!()
      order = paid_order(ctx.user, [product_line(ctx.vase, 2), product_line(ctx.plate, 1)])
      :ok = Handler.handle_order_event(:paid, order)
      {:ok, refunded} = Billing.mark_order_refunded(Billing.get_order(order.uuid))

      %{keeper: keeper, order: refunded}
    end

    test "tells the keeper by default, and leaves the stock", ctx do
      assert StockTracking.refund_action() == "notify"

      assert :ok = Handler.handle_order_event(:refunded, ctx.order)

      assert receipts() == []
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 3)
      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "Order #{ctx.order.order_number} was refunded"
      assert text =~ "Vase × 2"
      assert text =~ "Plate × 1"
    end

    test "tells nobody twice", ctx do
      assert :ok = Handler.handle_order_event(:refunded, ctx.order)
      once = count_notifications(@refund_action)
      assert once > 0

      assert :ok = Handler.handle_order_event(:refunded, ctx.order)

      assert count_notifications(@refund_action) == once
    end

    test "puts the goods back where they were taken from, when set to", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")

      assert :ok = Handler.handle_order_event(:refunded, ctx.order)

      assert [receipt] = receipts()
      assert receipt.status == "posted"
      assert receipt.external_ref == ctx.order.order_number <> "/return"
      assert receipt.location_uuid == ctx.location
      assert receipt.source_refs == [%{"type" => "shop_order", "uuid" => ctx.order.uuid}]
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 5)
      assert Decimal.equal?(on_hand(ctx.plate.uuid), 5)
      assert count_notifications(@refund_action) == 0
    end

    test "a second delivery puts nothing back twice", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")

      assert :ok = Handler.handle_order_event(:refunded, ctx.order)
      assert :ok = Handler.handle_order_event(:refunded, ctx.order)

      assert [_one] = receipts()
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 5)
    end

    test "a receipt Warehouse refuses tells the keeper instead", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")

      Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
        goods_receipts: __MODULE__
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :stock_tracking_modules) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Handler.handle_order_event(:refunded, ctx.order)
        end)

      assert log =~ "was refused"
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 3)
      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "Vase × 2"
    end

    test "a :refunded for an order that is not refunded changes nothing", ctx do
      assert :ok = Handler.handle_order_event(:refunded, %{ctx.order | status: "paid"})

      assert count_notifications(@refund_action) == 0
    end
  end

  describe "a refunded order with nothing written off" do
    setup ctx do
      %{keeper: keeper!(), order: paid_order(ctx.user, [product_line(ctx.vase, 2)])}
    end

    test "tells nobody when its sale was never written off", ctx do
      {:ok, refunded} = Billing.mark_order_refunded(ctx.order)

      assert :ok = Handler.handle_order_event(:refunded, refunded)

      assert receipts() == []
      assert count_notifications(@refund_action) == 0
    end

    test "tells the keeper when it was short, whatever the setting", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")
      put_stock!(ctx.vase.uuid, 1)
      :ok = Handler.handle_order_event(:paid, ctx.order)
      {:ok, refunded} = Billing.mark_order_refunded(Billing.get_order(ctx.order.uuid))

      assert :ok = Handler.handle_order_event(:refunded, refunded)

      assert receipts() == []
      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "short of stock when paid"
    end
  end

  describe "with the warehouse lines kept by options" do
    @describetag :warehouse_line_options

    setup ctx do
      {:ok, true} = StockTracking.set_lines_by_options(true)

      on_exit(fn ->
        PhoenixKit.Settings.update_boolean_setting_with_module(
          "shop_warehouse_lines_by_options",
          false,
          "shop"
        )
      end)

      %{keeper: keeper!(), lines: [sized(ctx.vase, 2, "M"), sized(ctx.vase, 1, "L")]}
    end

    defp sized(item, quantity, size) do
      product_line(item, quantity, %{
        "selected_specs" => %{"size" => size},
        "selected_spec_keys" => %{"size" => String.downcase(size)}
      })
    end

    defp options_of(lines), do: Enum.map(lines, &hd(&1["options"])["label"])

    test "a paid order writes off a line per combination, stock per item", ctx do
      assert :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, ctx.lines))

      assert [issue] = issues()
      assert Enum.map(issue.lines, & &1["issued_quantity"]) == ["2", "1"]
      assert options_of(issue.lines) == ["M", "L"]
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 2)
    end

    test "the refund receipt mirrors the lines, also after the setting is turned off", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")
      order = paid_order(ctx.user, ctx.lines)
      :ok = Handler.handle_order_event(:paid, order)
      {:ok, false} = StockTracking.set_lines_by_options(false)
      {:ok, refunded} = Billing.mark_order_refunded(Billing.get_order(order.uuid))

      assert :ok = Handler.handle_order_event(:refunded, refunded)

      assert [receipt] = receipts()
      assert Enum.map(receipt.lines, & &1["received_quantity"]) == ["2", "1"]
      assert options_of(receipt.lines) == ["M", "L"]
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 5)
    end

    test "the refund notice says which combination went out", ctx do
      order = paid_order(ctx.user, ctx.lines)
      :ok = Handler.handle_order_event(:paid, order)
      {:ok, refunded} = Billing.mark_order_refunded(Billing.get_order(order.uuid))

      assert :ok = Handler.handle_order_event(:refunded, refunded)

      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "Vase (Size: M) × 2"
      assert text =~ "Vase (Size: L) × 1"
    end

    test "a shortage is of the item, counting every combination", ctx do
      put_stock!(ctx.vase.uuid, 2)

      assert :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, ctx.lines))

      assert issues() == []
      assert [text | _] = notification_texts_for_action(@action)
      assert text =~ "Vase (needs 3, 2 on hand)"
    end

    test "the low-stock reminder stays one per item", ctx do
      {:ok, _} = MinStockSettings.set_min_quantity(ctx.vase.uuid, 3)

      assert :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, ctx.lines))

      assert [issue] = issues()

      assert [%{item_uuid: item_uuid, on_hand: on_hand}] =
               StockTracking.crossed_minimum(issue)

      assert item_uuid == ctx.vase.uuid
      assert Decimal.equal?(on_hand, 2)
      assert [_text | _] = notification_texts_for_action(@low_action)
    end
  end

  describe "a warehouse that refuses the options" do
    setup ctx do
      keeper = keeper!()

      Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
        goods_issues: PhoenixKitEcommerce.OrderStockHandlerTest.RefusesOptions,
        line_options: PhoenixKitEcommerce.Test.FakeWarehouse.LineOptions
      )

      {:ok, true} = StockTracking.set_lines_by_options(true)

      on_exit(fn ->
        Application.delete_env(:phoenix_kit_ecommerce, :stock_tracking_modules)

        PhoenixKit.Settings.update_boolean_setting_with_module(
          "shop_warehouse_lines_by_options",
          false,
          "shop"
        )
      end)

      lines =
        for {quantity, size} <- [{2, "M"}, {1, "L"}] do
          product_line(ctx.vase, quantity, %{
            "selected_specs" => %{"size" => size},
            "selected_spec_keys" => %{"size" => String.downcase(size)}
          })
        end

      %{keeper: keeper, lines: lines}
    end

    defp posted_lines do
      receive do
        {:create_and_post, lines} -> [lines | posted_lines()]
      after
        0 -> []
      end
    end

    test "writes the order off with one summed line per item, and logs it", ctx do
      order = paid_order(ctx.user, ctx.lines)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = Handler.handle_order_event(:paid, order)
        end)

      assert log =~ "refused the product options"
      assert log =~ order.order_number

      assert [split, summed] = posted_lines()
      assert length(split) == 2
      assert [%{"issued_quantity" => "3"} = line] = summed
      refute Map.has_key?(line, "options")

      {:ok, false} = StockTracking.set_lines_by_options(false)

      assert summed ==
               order.line_items
               |> PhoenixKitEcommerce.WarehouseSourceKind.item_lines()
               |> Enum.map(&Map.put(&1, "issued_quantity", &1["required_quantity"]))

      assert [%{status: "posted"}] = issues()
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 2)
    end

    test "still tells the keeper of a shortage, per item", ctx do
      put_stock!(ctx.vase.uuid, 2)

      assert :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, ctx.lines))

      assert issues() == []
      assert [text | _] = notification_texts_for_action(@action)
      assert text =~ "Vase (needs 3, 2 on hand)"
    end

    test "passes on a refusal of the summed lines, after one retry", ctx do
      Process.put(:refuse_everything, true)
      order = paid_order(ctx.user, ctx.lines)

      assert {:error, :invalid_lines} = Handler.handle_order_event(:paid, order)
      assert [_split, _summed] = posted_lines()
    end

    test "falls back from a duplicate-lines refusal too", ctx do
      Process.put(:refusal, {:duplicate_lines, [ctx.vase.uuid]})

      assert :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, ctx.lines))

      assert [_split, [%{"issued_quantity" => "3"}]] = posted_lines()
      assert [%{status: "posted"}] = issues()
    end

    test "does not retry lines that carried no options", ctx do
      Process.put(:refuse_everything, true)
      order = paid_order(ctx.user, [product_line(ctx.vase, 1)])

      assert {:error, :invalid_lines} = Handler.handle_order_event(:paid, order)
      assert [_only] = posted_lines()
    end
  end

  describe "a write-off that reaches the minimum" do
    setup ctx do
      keeper = keeper!()
      {:ok, _} = MinStockSettings.set_min_quantity(ctx.vase.uuid, 3)
      %{keeper: keeper}
    end

    test "tells the keeper", ctx do
      order = paid_order(ctx.user, [product_line(ctx.vase, 2)])

      assert :ok = Handler.handle_order_event(:paid, order)

      assert [text] = notification_texts_for_action(@low_action) |> Enum.uniq()
      assert text == "Low stock: Vase (3 on hand, minimum 3)"
    end

    test "once per crossing, not on every sale below it", ctx do
      :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, [product_line(ctx.vase, 2)]))
      once = count_notifications(@low_action)
      assert once > 0

      :ok = Handler.handle_order_event(:paid, paid_order(ctx.user, [product_line(ctx.vase, 1)]))

      assert count_notifications(@low_action) == once
    end

    test "says nothing above the minimum, or for an item without one", ctx do
      order = paid_order(ctx.user, [product_line(ctx.vase, 1), product_line(ctx.plate, 4)])

      assert :ok = Handler.handle_order_event(:paid, order)

      assert count_notifications(@low_action) == 0
    end

    test "a redelivery says nothing again", ctx do
      order = paid_order(ctx.user, [product_line(ctx.vase, 2)])
      :ok = Handler.handle_order_event(:paid, order)
      once = count_notifications(@low_action)

      :ok = Handler.handle_order_event(:paid, order)

      assert count_notifications(@low_action) == once
    end
  end

  describe "a refund that lands while the sale is being written off" do
    setup ctx do
      keeper = keeper!()

      Application.put_env(:phoenix_kit_ecommerce, :stock_tracking_modules,
        goods_issues: PhoenixKitEcommerce.OrderStockHandlerTest.RefundDuringWriteOff
      )

      on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, :stock_tracking_modules) end)

      %{keeper: keeper, order: paid_order(ctx.user, [product_line(ctx.vase, 2)])}
    end

    test "is told to the keeper by the write-off", ctx do
      assert :ok = Handler.handle_order_event(:paid, ctx.order)

      assert [%{status: "posted"}] = issues()
      assert Billing.get_order(ctx.order.uuid).status == "refunded"
      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "Vase × 2"
    end

    test "is told once, whichever delivery comes second", ctx do
      assert :ok = Handler.handle_order_event(:paid, ctx.order)
      once = count_notifications(@refund_action)
      assert once > 0

      assert :ok = Handler.handle_order_event(:refunded, Billing.get_order(ctx.order.uuid))

      assert count_notifications(@refund_action) == once
    end

    test "puts the goods back once, when set to", ctx do
      {:ok, "receipt"} = StockTracking.set_refund_action("receipt")

      assert :ok = Handler.handle_order_event(:paid, ctx.order)
      assert :ok = Handler.handle_order_event(:refunded, Billing.get_order(ctx.order.uuid))

      assert [%{status: "posted"}] = issues()
      assert [%{status: "posted"}] = receipts()
      assert Decimal.equal?(on_hand(ctx.vase.uuid), 5)
    end

    test "is told for an order that was short", ctx do
      put_stock!(ctx.vase.uuid, 1)

      assert :ok = Handler.handle_order_event(:paid, ctx.order)

      assert issues() == []
      assert [text | _] = notification_texts_for_action(@refund_action)
      assert text =~ "short of stock when paid"
    end
  end

  # Stands in for `GoodsReceipts` in the refused-receipt test.
  def create_and_post(_attrs, _performed_by), do: {:error, :invalid_lines}

  defp receipts, do: GoodsReceipts.list_goods_receipts()

  test "an order placed at the checkout carries what the write-off needs", %{vase: vase} do
    product = CatalogueSource.get_product(vase.uuid, [])
    {:ok, method} = Shop.create_shipping_method(%{"name" => "Post", "price" => Decimal.new("5")})
    {:ok, cart} = Shop.create_cart(session_id: "stock-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, product, 2)
    {:ok, cart} = Shop.set_cart_shipping(cart, method, "US")
    {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: complete_billing("US"))

    {:ok, confirmed} = Billing.confirm_order(order)
    {:ok, paid} = Billing.mark_order_paid(confirmed)

    assert :ok = OrderEventWorker.perform(event_job(paid))

    assert [%{external_ref: number, lines: [%{"name" => "Vase"}]}] = issues()
    assert number == order.order_number
    assert Decimal.equal?(on_hand(vase.uuid), 3)
  end

  defp keeper! do
    user = fixture_user()
    role = Roles.get_role_by_name("Admin")
    {:ok, _} = Roles.assign_role(user, "Admin")
    {:ok, _} = Permissions.grant_permission(role.uuid, "shop.manage_carts")
    user
  end
end

defmodule PhoenixKitEcommerce.OrderStockHandlerTest.RefundDuringWriteOff do
  @moduledoc false
  # Stands in for `GoodsIssues`: the order is refunded while its sale is being
  # posted, the overlap of two deliveries in the order they can really run.

  @compile {:no_warn_undefined, PhoenixKitWarehouse.GoodsIssues}

  def create_and_post(%{source_refs: [%{"uuid" => order_uuid}]} = attrs, performed_by) do
    {:ok, _refunded} =
      order_uuid |> PhoenixKitBilling.get_order() |> PhoenixKitBilling.mark_order_refunded()

    PhoenixKitWarehouse.GoodsIssues.create_and_post(attrs, performed_by)
  end
end

defmodule PhoenixKitEcommerce.OrderStockHandlerTest.RefusesOptions do
  @moduledoc false

  @compile {:no_warn_undefined, [PhoenixKitWarehouse.GoodsIssues]}

  # Refuses any line that carries options; everything with `:refuse_everything`
  # in the process dictionary. The handler runs in the test process.
  def create_and_post(%{lines: lines} = attrs, performed_by) do
    send(self(), {:create_and_post, lines})

    if Process.get(:refuse_everything) || Enum.any?(lines, &Map.has_key?(&1, "options")),
      do: {:error, Process.get(:refusal, :invalid_lines)},
      else: PhoenixKitWarehouse.GoodsIssues.create_and_post(attrs, performed_by)
  end
end
