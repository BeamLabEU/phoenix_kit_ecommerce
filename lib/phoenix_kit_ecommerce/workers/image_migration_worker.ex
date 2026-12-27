defmodule PhoenixKitEcommerce.Workers.ImageMigrationWorker do
  @moduledoc """
  Oban worker for migrating product images from external URLs to Storage module.

  Processes a single product per job, downloading all legacy images and updating
  the product with Storage UUIDs.

  ## Job Arguments

    * `"product_uuid"` - The product UUID to migrate
    * `"user_uuid"` - The user UUID for ownership of stored files

  ## Queue

  Uses the `shop_imports` queue with max 3 attempts.

  ## Usage

      # Queue a single product for migration
      %{product_uuid: product_uuid, user_uuid: user_uuid}
      |> ImageMigrationWorker.new()
      |> Oban.insert()

  """

  use Oban.Worker, queue: :shop_imports, max_attempts: 3

  import Ecto.Query, warn: false

  require Logger

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Events
  alias PhoenixKitEcommerce.Services.ImageDownloader

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"product_uuid" => product_uuid, "user_uuid" => user_uuid}}) do
    Logger.info("Starting image migration for product #{product_uuid}")

    case Shop.get_product(product_uuid) do
      nil ->
        Logger.warning("Product not found: #{product_uuid}")
        {:error, :product_not_found}

      product ->
        migrate_product_images(product, user_uuid)
    end
  end

  # Backward-compat: jobs queued before the product_id → product_uuid rename
  def perform(%Oban.Job{args: %{"product_id" => product_uuid, "user_uuid" => user_uuid}}) do
    perform(%Oban.Job{args: %{"product_uuid" => product_uuid, "user_uuid" => user_uuid}})
  end

  # Backward-compat: jobs queued with both old keys (product_id + user_id)
  def perform(%Oban.Job{args: %{"product_id" => product_uuid, "user_id" => user_uuid}}) do
    perform(%Oban.Job{args: %{"product_uuid" => product_uuid, "user_uuid" => user_uuid}})
  end

  # The downloads run OUTSIDE any transaction: holding the product row
  # FOR UPDATE across network downloads blocked every add-to-cart and
  # checkout of this product (which lock the same row) for the whole
  # download, and kept a pooled connection idle in transaction. The row is
  # locked only for the short write, which re-checks that no other run
  # migrated it meanwhile.
  defp migrate_product_images(product, user_uuid) do
    repo = PhoenixKit.Config.get_repo()

    if already_migrated?(product) do
      Logger.info("Product #{product.uuid} already has image_uuids, skipping migration")
      :ok
    else
      with :ok <- validate_product_for_migration(product),
           {:ok, url_to_file_uuid} <- download_images(product, user_uuid) do
        write_migrated_images(repo, product, url_to_file_uuid)
      end
    end
  end

  # `product` is the row the downloads were made from. The write clears the
  # legacy image fields, so a row whose images changed meanwhile (a re-import)
  # is not written: its new URLs were never downloaded and would be lost. The
  # error makes Oban retry with the current images.
  @doc false
  def write_migrated_images(_repo, _product, :nothing_to_migrate), do: :ok

  def write_migrated_images(repo, %{uuid: product_uuid} = product, url_to_file_uuid) do
    repo.transaction(fn ->
      locked_product =
        Ecto.Query.from(p in PhoenixKitEcommerce.Product,
          where: p.uuid == ^product_uuid,
          lock: "FOR UPDATE"
        )
        |> repo.one()

      cond do
        is_nil(locked_product) ->
          Logger.warning("Product #{product_uuid} not found during migration")
          {:error, :product_not_found}

        already_migrated?(locked_product) ->
          Logger.info("Product #{product_uuid} already has image_uuids, skipping migration")
          :ok

        collect_image_urls(locked_product) != collect_image_urls(product) ->
          Logger.warning("Product #{product_uuid} changed its images during migration")
          {:error, :images_changed}

        true ->
          update_product_with_storage_uuids(locked_product, url_to_file_uuid)
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp already_migrated?(product) do
    # Check if product has any storage-based images
    has_featured_image_uuid = not is_nil(product.featured_image_uuid)
    has_image_uuids = is_list(product.image_uuids) and product.image_uuids != []

    has_featured_image_uuid or has_image_uuids
  end

  defp validate_product_for_migration(product) do
    cond do
      is_nil(product.title) or product.title == %{} ->
        Logger.warning("Product #{product.uuid} missing title, skipping migration")
        {:error, :missing_title}

      is_nil(product.slug) or product.slug == %{} ->
        Logger.warning("Product #{product.uuid} missing slug, skipping migration")
        {:error, :missing_slug}

      true ->
        :ok
    end
  end

  # `{:ok, url => file_uuid}`, `{:ok, :nothing_to_migrate}` or an error.
  defp download_images(product, user_uuid) do
    # Collect all unique image URLs from product
    image_urls = collect_image_urls(product)

    if Enum.empty?(image_urls) do
      Logger.info("No legacy images found for product #{product.uuid}")
      {:ok, :nothing_to_migrate}
    else
      # Validate URLs first to skip unavailable images
      {valid_urls, invalid_urls} = ImageDownloader.validate_urls(image_urls)

      if invalid_urls != [] do
        Logger.warning(
          "Product #{product.uuid}: #{length(invalid_urls)} invalid URLs skipped: #{inspect(invalid_urls)}"
        )
      end

      if valid_urls == [] do
        Logger.warning("Product #{product.uuid}: All image URLs invalid, marking as failed")
        {:error, :all_urls_invalid}
      else
        Logger.info("Migrating #{length(valid_urls)} valid images for product #{product.uuid}")

        # Download and store all images
        results =
          ImageDownloader.download_batch(valid_urls, user_uuid,
            concurrency: 3,
            timeout: 60_000,
            on_progress: fn url, result, index, total ->
              broadcast_progress(product.uuid, index, total, url, result)
            end
          )

        # Build URL -> file_uuid mapping
        {:ok, build_url_mapping(results)}
      end
    end
  end

  defp collect_image_urls(product) do
    urls = []

    # Add featured_image URL if present
    urls =
      if is_binary(product.featured_image) and String.starts_with?(product.featured_image, "http") do
        [product.featured_image | urls]
      else
        urls
      end

    # Add all images from the legacy images array
    legacy_image_urls =
      (product.images || [])
      |> Enum.flat_map(fn
        %{"src" => src} when is_binary(src) -> [src]
        src when is_binary(src) -> [src]
        _ -> []
      end)
      |> Enum.filter(&String.starts_with?(&1, "http"))

    # Combine and deduplicate
    (urls ++ legacy_image_urls)
    |> Enum.uniq()
  end

  defp build_url_mapping(results) do
    results
    |> Enum.reduce(%{}, fn
      {url, {:ok, file_uuid}}, acc ->
        Map.put(acc, url, file_uuid)

      {url, {:error, reason}}, acc ->
        Logger.warning("Failed to download image #{url}: #{inspect(reason)}")
        acc
    end)
  end

  defp update_product_with_storage_uuids(product, url_to_file_uuid) do
    if map_size(url_to_file_uuid) == 0 do
      Logger.warning("No images were successfully downloaded for product #{product.uuid}")
      {:error, :no_images_downloaded}
    else
      # Map featured_image to featured_image_uuid
      featured_image_uuid = Map.get(url_to_file_uuid, product.featured_image)

      # Map legacy images to image_uuids, preserving order from original images array
      image_uuids =
        (product.images || [])
        |> Enum.flat_map(fn
          %{"src" => src} -> [src]
          src when is_binary(src) -> [src]
          _ -> []
        end)
        |> Enum.map(&Map.get(url_to_file_uuid, &1))
        |> Enum.reject(&is_nil/1)

      # If no featured_image_uuid but we have image_uuids, use the first one
      featured_image_uuid = featured_image_uuid || List.first(image_uuids)

      # Ensure featured image is first in image_uuids (no duplicates)
      image_uuids =
        if featured_image_uuid && featured_image_uuid in image_uuids do
          [featured_image_uuid | Enum.reject(image_uuids, &(&1 == featured_image_uuid))]
        else
          image_uuids
        end

      # Update variant image mappings in metadata if present
      metadata = update_image_mappings(product.metadata, url_to_file_uuid)

      attrs = %{
        featured_image_uuid: featured_image_uuid,
        image_uuids: image_uuids,
        metadata: metadata,
        # Clear legacy fields after successful migration
        images: [],
        featured_image: nil
      }

      case Shop.update_product(product, attrs) do
        {:ok, updated_product} ->
          Logger.info(
            "Successfully migrated images for product #{product.uuid}: " <>
              "featured_image_uuid=#{featured_image_uuid}, image_uuids=#{length(image_uuids)}"
          )

          broadcast_complete(product.uuid, length(image_uuids))
          {:ok, updated_product}

        {:error, changeset} ->
          Logger.error("Failed to update product #{product.uuid}: #{inspect(changeset.errors)}")
          {:error, changeset}
      end
    end
  end

  defp update_image_mappings(nil, _url_to_file_uuid), do: nil

  defp update_image_mappings(metadata, url_to_file_uuid) when is_map(metadata) do
    case Map.get(metadata, "_image_mappings") do
      nil ->
        metadata

      mappings when is_map(mappings) ->
        updated_mappings = convert_image_mappings(mappings, url_to_file_uuid)
        Map.put(metadata, "_image_mappings", updated_mappings)
    end
  end

  defp update_image_mappings(metadata, _url_to_file_uuid), do: metadata

  defp convert_image_mappings(mappings, url_to_file_uuid) do
    Map.new(mappings, fn {option_key, value_map} ->
      updated_value_map =
        Map.new(value_map, fn {value, image_ref} ->
          {value, convert_url_to_file_uuid(image_ref, url_to_file_uuid)}
        end)

      {option_key, updated_value_map}
    end)
  end

  defp convert_url_to_file_uuid(image_ref, url_to_file_uuid)
       when is_binary(image_ref) do
    if String.starts_with?(image_ref, "http") do
      Map.get(url_to_file_uuid, image_ref, image_ref)
    else
      image_ref
    end
  end

  defp convert_url_to_file_uuid(image_ref, _url_to_file_uuid), do: image_ref

  # PubSub broadcasts for progress tracking

  defp broadcast_progress(product_uuid, index, total, url, result) do
    status = if match?({:ok, _}, result), do: :success, else: :failed

    Events.broadcast_image_migration(
      product_uuid,
      {:image_progress,
       %{
         product_uuid: product_uuid,
         current: index,
         total: total,
         url: url,
         status: status
       }}
    )
  end

  defp broadcast_complete(product_uuid, image_count) do
    Events.broadcast_image_migration(
      product_uuid,
      {:migration_complete,
       %{
         product_uuid: product_uuid,
         images_migrated: image_count
       }}
    )

    # Also broadcast to the batch migration topic
    Events.broadcast_image_migration_batch(
      {:product_migrated, %{product_uuid: product_uuid, images_migrated: image_count}}
    )
  end
end
