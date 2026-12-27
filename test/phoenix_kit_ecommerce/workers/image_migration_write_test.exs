defmodule PhoenixKitEcommerce.Workers.ImageMigrationWriteTest do
  @moduledoc """
  The downloads run without a lock, so the write must notice that the product's
  images changed meanwhile: it clears the legacy fields, and a URL that was
  never downloaded would be lost with them.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Workers.ImageMigrationWorker

  @old "https://images.example.com/old.jpg"
  @new "https://images.example.com/new.jpg"

  setup do
    n = System.unique_integer([:positive])

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Migrated #{n}"},
        "slug" => %{"en" => "migrated-#{n}"},
        "price" => Decimal.new("1.00"),
        "status" => "active",
        "images" => [%{"src" => @old}]
      })

    {:ok, product: product}
  end

  test "images replaced during the download are kept and the job is retried", %{product: product} do
    {:ok, _} = Shop.update_product(product, %{images: [%{"src" => @new}]})

    assert {:error, :images_changed} =
             ImageMigrationWorker.write_migrated_images(Repo, product, %{
               @old => UUIDv7.generate()
             })

    reloaded = Shop.get_product(product.uuid)
    assert [%{"src" => @new}] = reloaded.images
    assert reloaded.image_uuids in [nil, []]
  end
end
