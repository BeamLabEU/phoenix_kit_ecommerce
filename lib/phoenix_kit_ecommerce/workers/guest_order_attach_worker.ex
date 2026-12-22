defmodule PhoenixKitEcommerce.Workers.GuestOrderAttachWorker do
  @moduledoc """
  Gives one account its earlier guest orders
  (`PhoenixKitEcommerce.GuestOrderAttach.run/2`).

  On `default`, a queue every host runs, so it does not wait behind an import.
  It starts a few seconds after it is queued. A proof made inside a transaction
  is announced before the commit, so the job carries the proof's time and
  snoozes until the account shows it, for a minute at most. Unique only while
  it waits, so several proofs become one job with the newest time, and one that
  arrives after it started queues another, which reads the account again. More
  orders than one run takes: the job snoozes and takes the next lot, each with
  a notification of its own.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [keys: [:user_uuid], period: :infinity, states: :scheduled]

  alias PhoenixKit.Users.Auth
  alias PhoenixKitEcommerce.CoreEmailProof
  alias PhoenixKitEcommerce.GuestOrderAttach

  @delay_seconds 5
  # How long after a proof the job still waits to read it.
  @proof_wait_seconds 60

  @doc "Queues the run for one account, after the proof made at `proven_at`."
  @spec enqueue(String.t(), DateTime.t() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(user_uuid, proven_at \\ nil) when is_binary(user_uuid) do
    args = %{user_uuid: user_uuid, proven_at: proven_at && DateTime.to_iso8601(proven_at)}

    args
    |> new(schedule_in: @delay_seconds, replace: [scheduled: [:args]])
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_uuid" => user_uuid} = args}) do
    if awaiting_proof?(user_uuid, args["proven_at"]),
      do: {:snooze, @delay_seconds},
      else: attach(user_uuid)
  end

  defp attach(user_uuid) do
    case GuestOrderAttach.run(user_uuid) do
      {:ok, _count} -> :ok
      {:more, _count} -> {:snooze, @delay_seconds}
      {:error, reason} -> {:error, reason}
    end
  end

  # A recent proof the account does not show yet: its transaction is open. An
  # old one that never showed was rolled back or dropped; stop waiting.
  defp awaiting_proof?(user_uuid, announced) when is_binary(announced) do
    with {:ok, announced, _offset} <- DateTime.from_iso8601(announced),
         true <- DateTime.diff(DateTime.utc_now(), announced) < @proof_wait_seconds,
         true <- CoreEmailProof.available?(),
         %{} = user <- Auth.get_user(user_uuid) do
      case CoreEmailProof.recorded_at(user) do
        nil -> true
        recorded -> DateTime.compare(recorded, announced) == :lt
      end
    else
      _ -> false
    end
  end

  defp awaiting_proof?(_user_uuid, _announced), do: false
end
