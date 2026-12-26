defmodule PhoenixKitEcommerce.Web.ImportsRetryTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Web.Imports

  # Regression: a retry rebuilt the job from the uuid, path, language and
  # config only, so it reran the file with no option mappings and no images.
  test "a retry carries the first run's options" do
    mappings = [%{"csv_name" => "Size", "slot_key" => "size"}]

    log = %{
      uuid: "old",
      file_path: "/tmp/x.csv",
      options: %{
        "option_mappings" => mappings,
        "config_uuid" => "c1",
        "language" => "et",
        "download_images" => true,
        "skip_empty_categories" => true
      }
    }

    args = Imports.retry_worker_args(log, %{uuid: "new"}, "en")

    assert args.import_log_uuid == "new"
    assert args.language == "et"
    assert args.option_mappings == mappings
    assert args.download_images == true
    assert args.skip_empty_categories == true
  end

  test "a log written before the options were stored keeps the old defaults" do
    log = %{uuid: "old", file_path: "/tmp/x.csv", options: %{"config_uuid" => "c1"}}
    args = Imports.retry_worker_args(log, %{uuid: "new"}, "en")

    assert args.language == "en"
    assert args.option_mappings == []
    assert args.download_images == false
    assert args.skip_empty_categories == false
  end
end
