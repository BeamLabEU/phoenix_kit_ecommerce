defmodule PhoenixKitEcommerce.Workers.OrderEmailWorker do
  @moduledoc """
  Sends one email of a shop order. See `PhoenixKitEcommerce.OrderEmails`.

  On `default`, a queue every host runs: a buyer's confirmation must not wait
  behind a long import on `shop_imports`, and a send is short. `{:error, _}` or a
  raise retries with Oban's backoff; an order that is gone will not come back.
  `{:snooze, seconds}` is an email another delivery holds: the job comes back
  when that claim has run out, and finds the email marked or sends it.

  The shipped email's job also carries the shipment (`"shipment_uuid"`), which is
  part of its unique key: each shipment of an order gets its own.

  A job is unique only while it waits or runs (the states below): one queued
  again then is the same job. A completed job does not block a later one, which
  may have something to send that the first had not (a shipped email whose
  first job found the shipment not on its way yet, or the switch off); an
  email that went is never sent again, because the delivery reads its mark
  (`OrderEmails.deliver/3`).
  """

  # Written out rather than `:incomplete`, which also names `:suspended`: an
  # Oban schema older than version 14 has no such state, and the insert fails
  # there (`PhoenixKit.ObanSchema`).
  use Oban.Worker,
    queue: :default,
    max_attempts: 10,
    unique: [
      keys: [:order_uuid, :email, :shipment_uuid],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce.OrderEmails

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"order_uuid" => order_uuid, "email" => email} = args}) do
    case Billing.get_order(order_uuid) do
      nil -> {:cancel, :order_not_found}
      order -> OrderEmails.deliver(email, order, shipment_uuid: args["shipment_uuid"])
    end
  end
end
