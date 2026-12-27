defmodule PhoenixKitEcommerce.EmptyCategoriesTest do
  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKitEcommerce, as: Shop

  defp category(attrs \\ %{}) do
    n = System.unique_integer([:positive])
    {:ok, category} = Shop.create_category(Map.merge(%{"name" => %{"en" => "Cat #{n}"}}, attrs))
    category
  end

  # Regression: a parent with no direct products counted as empty, so the
  # post-import cleanup deleted it and its children moved to the top level.
  test "a parent whose products live in its subcategories is not empty" do
    parent = category()
    child = category(%{"parent_uuid" => parent.uuid})
    lonely = category()

    {:ok, _} =
      Shop.create_product(%{
        "title" => %{"en" => "Shirt #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("5.00"),
        "status" => "active",
        "category_uuid" => child.uuid
      })

    empty = Enum.map(Shop.list_empty_categories(), & &1.uuid)

    assert lonely.uuid in empty
    refute parent.uuid in empty
    refute child.uuid in empty
  end
end
