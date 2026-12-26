defmodule PhoenixKitEcommerce.Workers.CSVImportWorkerTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Workers.CSVImportWorker

  describe "safe_import_metadata/1" do
    test "keeps the counts and drops the per-row error list and uuids" do
      # Regression: to_string/1 on error_details (a list of maps) raised
      # after the import committed, so Oban retried a finished import.
      stats = %{
        imported_count: 3,
        error_count: 1,
        error_details: [%{"handle" => "a", "error" => "bad"}],
        product_uuids: ["u1", "u2"],
        reason: "timeout"
      }

      assert CSVImportWorker.safe_import_metadata(stats) == %{
               "imported_count" => "3",
               "error_count" => "1",
               "reason" => "timeout"
             }
    end
  end

  describe "row_handle/1" do
    test "reads the handle from a language-keyed slug map or a plain slug" do
      assert CSVImportWorker.row_handle(%{slug: %{"en" => "red-shirt"}}) == "red-shirt"
      assert CSVImportWorker.row_handle(%{slug: "blue-shirt"}) == "blue-shirt"
      assert CSVImportWorker.row_handle(%{title: "x"}) == nil
    end
  end
end
