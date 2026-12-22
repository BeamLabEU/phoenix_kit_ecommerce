defmodule PhoenixKitEcommerce.Web.OrderAccountHTML do
  @moduledoc """
  The cards behind a guest account link: bare cards in the host's root layout,
  like the checkout claim page. The first one's form posts back to the same
  address (`<.form>` adds the CSRF token); the second is what the post answers
  when the account's password has to be reset first.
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

  attr :order_number, :string, required: true
  attr :attach_on?, :boolean, required: true
  attr :signed_in?, :boolean, required: true
  attr :reset_path, :string, required: true
  attr :shop_path, :string, required: true
  attr :flash, :map, default: %{}

  @doc "The card for an account somebody besides the buyer may be able to enter."
  def reset_required(assigns) do
    ~H"""
    <div id="order-account-page" class="min-h-screen flex items-center justify-center bg-base-200 p-4">
      <div class="card bg-base-100 shadow-xl w-full max-w-lg">
        <div id="order-account-reset" class="card-body gap-4">
          <h1 class="card-title text-xl">{gettext("Reset the password to add this order")}</h1>
          <p class="text-sm">
            {gettext(
              "Your order %{number} is placed. It was not added to the account with this email address yet: somebody besides you may be able to sign in to that account.",
              number: @order_number
            )}
          </p>
          <p class="text-sm">
            {if @attach_on?,
              do: gettext("Reset the password by email and the order is added by itself."),
              else:
                gettext(
                  "Reset the password by email, then open the link from the email again while it still works."
                )}
            {gettext(
              "A reset is not enough while the account has a passkey, a linked social sign-in or an API key."
            )}
          </p>
          <p :if={@signed_in?} class="text-sm">
            {gettext("Sign out first: the reset page is for signed-out visitors.")}
          </p>
          <a
            :if={!@signed_in?}
            id="order-account-reset-password"
            href={@reset_path}
            class="btn btn-primary btn-block"
          >
            {gettext("Reset the password by email")}
          </a>
          <a id="order-account-not-now" href={@shop_path} class="btn btn-ghost btn-block">
            {gettext("Not now")}
          </a>
        </div>
      </div>
    </div>
    """
  end
end
