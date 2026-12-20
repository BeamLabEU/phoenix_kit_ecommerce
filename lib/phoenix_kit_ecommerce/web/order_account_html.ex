defmodule PhoenixKitEcommerce.Web.OrderAccountHTML do
  @moduledoc """
  The card behind a guest account link: a bare card in the host's root layout,
  like the checkout claim page. One form posts back to the same address
  (`<.form>` adds the CSRF token).
  """

  use PhoenixKitEcommerce.Web, :html

  attr :order_number, :string, required: true
  attr :action, :string, required: true
  attr :flash, :map, default: %{}

  @doc "The card: what the button does, and the button."
  def card(assigns) do
    ~H"""
    <div id="order-account-page" class="min-h-screen flex items-center justify-center bg-base-200 p-4">
      <div class="card bg-base-100 shadow-xl w-full max-w-lg">
        <div class="card-body gap-4">
          <h1 class="card-title text-xl">{gettext("Create your account")}</h1>
          <p class="text-sm">
            {gettext("Your order %{number} was placed without an account.", number: @order_number)}
            {gettext(
              "Continue to create your account, add this order to it and sign in. Using this link shows that the address is yours."
            )}
          </p>
          <.form
            for={%{}}
            id="order-account-form"
            action={@action}
            method="post"
            class="flex flex-col gap-3"
          >
            <button
              type="submit"
              id="order-account-continue"
              class="btn btn-primary btn-block transition-transform hover:scale-[1.01]"
            >
              {gettext("Create my account")}
            </button>
          </.form>
        </div>
      </div>
    </div>
    """
  end
end
