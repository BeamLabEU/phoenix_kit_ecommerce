defmodule PhoenixKitEcommerce.GuestOrderAttach.Subscriber do
  @moduledoc """
  Hears that somebody signed in or confirmed an account, and queues
  `Workers.GuestOrderAttachWorker` for them (see
  `PhoenixKitEcommerce.GuestOrderAttach`). Started by
  `PhoenixKitEcommerce.children/0`.

  It listens to `PhoenixKit.Admin.Events`: `{:session_created, user, _}`,
  which core broadcasts for every session token it makes (password, magic
  link, OAuth, passkey, QR code, a module's own flow), and
  `{:user_confirmed, user}`, for an account confirmed later. Only the uuid is
  taken from an event.

  It runs beside the sign-in, never inside it, so nothing here can slow or
  fail one. A broadcast is not stored: one missed while this process restarts
  is made up at the account's next sign-in. A subscription that fails (a
  server that is not up yet) is retried every five seconds.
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
    {:ok, %{subscribed: MapSet.new()}}
  end

  @impl GenServer
  def handle_info(:subscribe, state), do: {:noreply, subscribe_all(state)}

  def handle_info({:session_created, %{uuid: uuid}, _token_info}, state) when is_binary(uuid) do
    queue(uuid)
    {:noreply, state}
  end

  def handle_info({:user_confirmed, %{uuid: uuid}}, state) when is_binary(uuid) do
    queue(uuid)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp queue(user_uuid) do
    if Shop.enabled?() and Shop.attach_guest_orders?() do
      case GuestOrderAttachWorker.enqueue(user_uuid) do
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

  defp subscribe_all(state) do
    pending =
      [
        {:sessions, &Events.subscribe_to_sessions/0},
        {:users, &Events.subscribe_to_users/0}
      ]
      |> Enum.reject(fn {name, _fun} -> MapSet.member?(state.subscribed, name) end)

    subscribed =
      for {name, fun} <- pending, safe_subscribe(name, fun) == :ok, into: state.subscribed do
        name
      end

    if MapSet.size(subscribed) < 2, do: Process.send_after(self(), :subscribe, @retry_ms)

    %{state | subscribed: subscribed}
  end

  defp safe_subscribe(name, fun) do
    case fun.() do
      :ok ->
        :ok

      other ->
        Logger.warning("[Shop] could not subscribe to #{name} events: #{inspect(other)}")
        :error
    end
  rescue
    error ->
      Logger.warning("[Shop] could not subscribe to #{name} events: #{inspect(error.__struct__)}")
      :error
  catch
    :exit, reason ->
      Logger.warning("[Shop] could not subscribe to #{name} events: #{inspect(reason)}")
      :error
  end
end
