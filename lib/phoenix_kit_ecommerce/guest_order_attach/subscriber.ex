defmodule PhoenixKitEcommerce.GuestOrderAttach.Subscriber do
  @moduledoc """
  Hears that the holder of an account proved its email address, and queues
  `Workers.GuestOrderAttachWorker` for them (see
  `PhoenixKitEcommerce.GuestOrderAttach`). Started by
  `PhoenixKitEcommerce.children/0`.

  It listens for `{:email_proven, user, …}` on the users topic of
  `PhoenixKit.Admin.Events`, which a core that records proofs sends on every
  new one. Only the uuid and the proof's time are taken from the event: the job
  reads the account again, and waits until that proof can be read. An older
  core never sends it.

  It runs beside the sign-in, never inside it, so nothing here can slow or
  fail one. A broadcast is not stored: one missed while this process restarts
  is made up at the account's next proof. A subscription that fails (a server
  that is not up yet) is retried every five seconds.
  """

  use GenServer

  require Logger

  alias PhoenixKit.Admin.Events
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Workers.GuestOrderAttachWorker

  @retry_ms 5_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(_opts) do
    send(self(), :subscribe)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:subscribe, state) do
    if subscribe() == :error, do: Process.send_after(self(), :subscribe, @retry_ms)
    {:noreply, state}
  end

  def handle_info({:email_proven, %{uuid: uuid}, %{} = proof}, state) when is_binary(uuid) do
    queue(uuid, Map.get(proof, :at))
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp queue(user_uuid, proven_at) do
    if Shop.enabled?() and Shop.attach_guest_orders?() do
      case GuestOrderAttachWorker.enqueue(user_uuid, proven_at) do
        {:ok, _job} -> :ok
        {:error, _reason} -> log_not_queued(user_uuid, "refused")
      end
    end
  rescue
    error -> log_not_queued(user_uuid, inspect(error.__struct__))
  catch
    :exit, _reason -> log_not_queued(user_uuid, "exit")
  end

  defp log_not_queued(user_uuid, why) do
    Logger.warning("[Shop] account #{user_uuid}: guest order attach not queued (#{why})")
  end

  defp subscribe do
    case Events.subscribe_to_users() do
      :ok ->
        :ok

      other ->
        log_not_subscribed(inspect(other))
    end
  rescue
    error -> log_not_subscribed(inspect(error.__struct__))
  catch
    :exit, reason -> log_not_subscribed(inspect(reason))
  end

  defp log_not_subscribed(why) do
    Logger.warning("[Shop] could not subscribe to user events: #{why}")
    :error
  end
end
