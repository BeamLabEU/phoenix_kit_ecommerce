defmodule PhoenixKitEcommerce.Web.Components.PaymentBlockedNotice do
  @moduledoc """
  The warning that no payment method can take this cart, for the cart and
  checkout pages. When to show it is `OnlinePayment.blocked?/2`.
  """

  use Phoenix.Component

  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitEcommerce.Errors

  attr :class, :string, default: nil

  def payment_blocked_notice(assigns) do
    ~H"""
    <div id="online-payment-unavailable" class={["alert alert-warning", @class]} role="alert">
      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
      <span>{Errors.message(:payment_not_possible)}</span>
    </div>
    """
  end
end
