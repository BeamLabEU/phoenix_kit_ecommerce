defmodule PhoenixKitEcommerce.Workers.UniqueStatesTest do
  @moduledoc """
  A unique job is checked against the states it names. `suspended` is in the
  `oban_job_state` enum only from Oban schema version 14, so on a host whose
  schema is older an insert that names it fails: the job is never queued, and
  a cron insert takes the other jobs of that minute with it.
  """
  use ExUnit.Case, async: true

  {:ok, modules} = :application.get_key(:phoenix_kit_ecommerce, :modules)

  @workers Enum.filter(modules, fn module ->
             Code.ensure_loaded?(module) and function_exported?(module, :__opts__, 0) and
               function_exported?(module, :perform, 1)
           end)

  test "the workers are found" do
    assert PhoenixKitEcommerce.Workers.OrderEmailWorker in @workers
    assert PhoenixKitEcommerce.Workers.ShipmentTrackingWorker in @workers
  end

  for worker <- @workers do
    test "#{inspect(worker)} is not unique on the suspended state" do
      case unquote(worker).new(%{}).changes[:unique] do
        nil -> :ok
        unique -> refute :suspended in List.wrap(unique.states)
      end
    end
  end
end
