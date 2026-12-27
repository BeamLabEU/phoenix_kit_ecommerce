defmodule PhoenixKitEcommerce.GuestCartAdoptRaceTest do
  @moduledoc """
  `merge_guest_cart/2` reads the guest cart without a lock. One finished with
  (converted, handed off) before the write must not be given to the user.

  Runs on committed data and real connections, like `API.ClaimsRaceTest`: one
  side holds the cart row, the real call waits for it.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.Test.Repo

  @moduletag :integration

  test "a guest cart that stopped being active meanwhile is not adopted" do
    session_id = "adopt-race-#{System.unique_integer([:positive])}"
    user_uuid = UUIDv7.generate()

    on_exit(fn ->
      unboxed(fn -> Repo.delete_all(from(c in Cart, where: c.session_id == ^session_id)) end)
    end)

    {:ok, guest} = unboxed(fn -> Shop.create_cart(session_id: session_id) end)
    test = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.one(from(c in Cart, where: c.uuid == ^guest.uuid, lock: "FOR UPDATE"))
            send(test, :holding)

            receive do
              :release ->
                Repo.update_all(from(c in Cart, where: c.uuid == ^guest.uuid),
                  set: [status: "merged"]
                )
            end
          end)
        end)
      end)

    assert_receive :holding, 5_000

    merge = Task.async(fn -> unboxed(fn -> Shop.merge_guest_cart(session_id, user_uuid) end) end)
    assert Task.yield(merge, 300) == nil, "merge_guest_cart/2 did not wait for the cart row"

    send(holder.pid, :release)
    assert {:ok, _} = Task.await(holder, 10_000)

    assert {:ok, nil} = Task.await(merge, 10_000)

    stored = unboxed(fn -> Repo.get!(Cart, guest.uuid) end)
    assert stored.status == "merged"
    assert stored.user_uuid == nil
    assert stored.session_id == session_id
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
