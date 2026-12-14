defmodule PhoenixKitEcommerce.CartMergeRaceTest do
  @moduledoc """
  `merge_guest_cart/2` against another consumer of the same guest cart: a
  cross-domain handoff (`CartMove`) that empties it and marks it `merged`
  while the sign-in on the source domain waits for the row. The merge reads
  the carts without a lock, so it must read the guest's lines again under the
  lock and copy nothing from a cart that is no longer active. Copying the
  stale lines put them in both carts.

  The SQL sandbox wraps a test in one transaction, so the calls here run on
  real connections (`unboxed_run`, as `CartRedenominateRaceTest` does) and the
  rows are committed and removed afterwards.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKit.Users.Auth
  alias PhoenixKitBilling.Currency
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.CartItem
  alias PhoenixKitEcommerce.Product
  alias PhoenixKitEcommerce.Test.Repo

  @moduletag :integration

  setup do
    unboxed(fn ->
      PhoenixKit.Cache.clear(:billing_currencies)
      Currency.put_request_currency(nil)
    end)

    :ok
  end

  test "a guest cart emptied by a handoff while the sign-in waited is not copied again" do
    {user, user_cart, session_id, guest} = carts!()

    holder = handoff_holds(guest)
    assert_receive :handoff_holds_the_row, 5_000

    merge = Task.async(fn -> unboxed(fn -> Shop.merge_guest_cart(session_id, user.uuid) end) end)
    await_lock_waiter(100)

    send(holder.pid, :commit)
    {:ok, :ok} = Task.await(holder, 10_000)

    assert {:ok, %Cart{uuid: uuid}} = Task.await(merge, 10_000)
    assert uuid == user_cart.uuid

    unboxed(fn ->
      assert Repo.all(from(i in CartItem, where: i.cart_uuid == ^user_cart.uuid)) == [],
             "the lines the handoff took were copied into the user's cart as well"

      guest = Repo.get!(Cart, guest.uuid)
      assert guest.status == "merged"
      refute guest.merged_into_cart_uuid == user_cart.uuid
    end)
  end

  test "two sign-ins of one browser at once copy the guest's lines once" do
    {user, user_cart, session_id, _guest} = carts!()

    outcomes =
      race([
        fn -> Shop.merge_guest_cart(session_id, user.uuid) end,
        fn -> Shop.merge_guest_cart(session_id, user.uuid) end
      ])

    assert Enum.all?(outcomes, &match?({:ok, _}, &1))

    unboxed(fn ->
      lines = Repo.all(from(i in CartItem, where: i.cart_uuid == ^user_cart.uuid))
      assert length(lines) == 2
      assert Enum.all?(lines, &(&1.quantity == 1)), "a line was copied twice"
    end)
  end

  # A signed-in user with an (empty) active cart, and a guest cart of two lines
  # under a shop session of the same browser.
  defp carts! do
    unboxed(fn ->
      {:ok, user} =
        Auth.register_user(%{
          email: "merge-race-#{System.unique_integer([:positive])}@example.com",
          password: "ValidPassword123!"
        })

      on_exit(fn -> delete_user(user) end)

      {:ok, user_cart} = Shop.create_cart(user_uuid: user.uuid)
      delete_on_exit(Cart, user_cart.uuid)

      session_id = "merge-race-#{System.unique_integer([:positive])}"
      {:ok, guest} = Shop.create_cart(session_id: session_id)
      delete_on_exit(Cart, guest.uuid)

      {:ok, guest} = Shop.add_to_cart(guest, product!(), 1)
      {:ok, guest} = Shop.add_to_cart(guest, product!(), 1)

      {user, user_cart, session_id, guest}
    end)
  end

  # What `CartMove` does to a guest cart it carries away: under the row lock,
  # its lines leave and it is marked `merged` into the target. Held open until
  # told to commit.
  defp handoff_holds(guest) do
    parent = self()

    Task.async(fn -> unboxed(fn -> hold_guest(guest, parent) end) end)
  end

  defp hold_guest(guest, parent), do: Repo.transaction(fn -> take_guest(guest, parent) end)

  defp take_guest(guest, parent) do
    Repo.one(from(c in Cart, where: c.uuid == ^guest.uuid, lock: "FOR UPDATE"))
    Repo.delete_all(from(i in CartItem, where: i.cart_uuid == ^guest.uuid))
    Repo.update_all(from(c in Cart, where: c.uuid == ^guest.uuid), set: [status: "merged"])
    send(parent, :handoff_holds_the_row)

    receive do
      :commit -> :ok
    end
  end

  defp lock_waiter? do
    unboxed(fn ->
      %{rows: [[waiting]]} =
        Repo.query!("""
        SELECT count(*) FROM pg_stat_activity
        WHERE datname = current_database() AND wait_event_type = 'Lock'
        """)

      waiting > 0
    end)
  end

  defp await_lock_waiter(0), do: flunk("the merge never waited for the guest cart's row")

  defp await_lock_waiter(attempts) do
    if lock_waiter?() do
      :ok
    else
      Process.sleep(50)
      await_lock_waiter(attempts - 1)
    end
  end

  defp product! do
    n = System.unique_integer([:positive])

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Merge Race Vase #{n}"},
        "price" => Decimal.new("12.50"),
        "status" => "active",
        "product_type" => "digital",
        "requires_shipping" => false,
        "weight_grams" => 0
      })

    delete_on_exit(Product, product.uuid)
    product
  end

  defp delete_user(user), do: unboxed(fn -> Repo.delete(user) end)

  defp delete_on_exit(schema, uuid) do
    on_exit(fn ->
      unboxed(fn -> Repo.delete_all(from(r in schema, where: r.uuid == ^uuid)) end)
    end)
  end

  defp race(funs) do
    parent = self()
    tasks = for fun <- funs, do: Task.async(fn -> wait_then(parent, fun) end)

    for _task <- tasks, do: assert_receive({:ready, _pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 30_000)
  end

  defp wait_then(parent, fun) do
    unboxed(fn ->
      send(parent, {:ready, self()})

      receive do
        :go -> fun.()
      end
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
