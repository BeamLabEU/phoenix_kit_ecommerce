defmodule PhoenixKitEcommerce.Workers.ShipmentTrackingWorker do
  @moduledoc """
  The shipments' half-hourly run (`PhoenixKitEcommerce.oban_crons/0`): moves the
  shipments stuck in `creating` for 10 minutes to `unknown`
  (`Shipments.sweep_stuck/0`), then asks the carriers how the open ones are
  doing (`Shipments.track_shipments/1`).

  On `default`, like the shop's other crons, so it does not wait behind an
  import; unlike them it is not short. The carrier groups are asked one after
  the other, each `track/2` call bounded by its 60-second facade timeout, so a
  run holds one `default` slot for about a minute per slow carrier (seconds
  when they answer). Runs do not overlap: the job is unique while one waits
  or runs, so the cron's next insert is skipped while a slow run still holds
  its slot. The window is six hours rather than for ever: a run orphaned in
  `executing` by a node that died (and no `Oban.Plugins.Lifeline` to rescue it)
  stops tracking for six hours at most, not for good. Should two meet anyway (a second node's cron, a job inserted by
  hand), every write is conditional, a write that misses weighs its update
  again against the shipment as it is now, and the shipped email goes once
  per shipment. One attempt: the next run asks again, and a carrier that
  failed is asked again then. Does nothing while the shop module is
  disabled.
  """

  # Written out rather than `:incomplete`, which also names `:suspended`: an
  # Oban schema older than version 14 has no such state, and the insert fails
  # there, with every other cron job of that minute (`PhoenixKit.ObanSchema`).
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 6 * 60 * 60, states: [:available, :scheduled, :executing, :retryable]]

  require Logger

  alias PhoenixKitEcommerce.Shipments

  @impl Oban.Worker
  def perform(_job) do
    if PhoenixKitEcommerce.enabled?() do
      swept = Shipments.sweep_stuck()
      %{groups: groups, failed: failed, updated: updated} = Shipments.track_shipments()

      if swept > 0 or failed > 0 or updated > 0 do
        Logger.info(
          "[Shop] shipments: #{swept} stuck moved to unknown, #{updated} updated, " <>
            "#{failed} of #{groups} carrier groups failed"
        )
      end
    end

    :ok
  end
end
