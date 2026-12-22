defmodule PhoenixKitEcommerce.Workers.GuestOrderAttachWorker do
  @moduledoc """
  Gives one account its earlier guest orders
  (`PhoenixKitEcommerce.GuestOrderAttach.run/2`).

  On `default`, a queue every host runs, so it does not wait behind an import.
  It starts a few seconds after it is queued: one sign-in can announce both a
  confirmation and a session, and the confirmation may still be inside its
  transaction. Unique only while it waits, so those become one job, and an
  event that arrives after it started queues another, which reads the account
  again. More orders than one run takes: the job snoozes and takes the next
  lot, each with a notification of its own.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [keys: [:user_uuid], period: :infinity, states: :scheduled]

  alias PhoenixKitEcommerce.GuestOrderAttach

  @delay_seconds 5

  @doc "Queues the run for one account."
  @spec enqueue(String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(user_uuid) when is_binary(user_uuid) do
    %{user_uuid: user_uuid} |> new(schedule_in: @delay_seconds) |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_uuid" => user_uuid}}) do
    case GuestOrderAttach.run(user_uuid) do
      {:ok, _count} -> :ok
      {:more, _count} -> {:snooze, @delay_seconds}
      {:error, reason} -> {:error, reason}
    end
  end
end
