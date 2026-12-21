defmodule PhoenixKitEcommerce.Web.Components.CheckoutSignIn do
  @moduledoc """
  The ways in a guest is offered at checkout: the sign-in methods core has
  switched on for this site, each one carrying a `return_to` that brings the
  buyer back to the checkout.

  The shop decides nothing about which methods exist. Core's
  `PhoenixKit.SignInOptions.for_page/2` makes the list (passkey, magic link, QR
  code, OAuth providers and the methods enabled modules add through
  `PhoenixKit.SignInMethod`) and
  `PhoenixKitWeb.Components.SignInOptions.sign_in_options/1` draws the same block
  as the log-in page, so a method core or a module adds later appears here with
  no change. The passkey is a LiveComponent of core's that answers its own
  events: the checkout defines no `handle_event` for it.

  Nothing here proves who anyone is, creates an account or touches the cart.
  A button is a link to core's own page or controller, which runs its own flow
  and ends in `PhoenixKitWeb.Users.Auth.log_in_user/4`; that call also merges the
  guest's session cart into the signed-in user's cart, for every kind of method.

  ## Older core

  `PhoenixKit.SignInOptions` first shipped after the 3.13.0 this package still
  accepts. On a core without it nothing is offered (the guest notice and the
  "Log in to continue" link of the email-exists card stay as they were) and the
  checkout never calls a missing function. Both core modules are named at run
  time (`options_module/0`, `component_module/0`), so the package compiles with
  no warning against either core; a literal call to a missing module would fail
  `--warnings-as-errors`.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitWeb.Components.Core.Icon

  @doc """
  The options for a guest's checkout socket, or `nil` for a signed-in buyer
  (who has nothing to sign in to) and on a core without `PhoenixKit.SignInOptions`.

  Call it from `mount/3`: core reads the visitor's address there only, and
  rate-limits the passkey on it.
  """
  @spec options(Phoenix.LiveView.Socket.t(), boolean()) :: struct() | nil
  def options(_socket, false), do: nil

  def options(socket, true) do
    if available?(), do: options_module().for_page(:login, socket: socket)
  end

  @doc "Whether the installed core has `PhoenixKit.SignInOptions` and its component."
  @spec available?() :: boolean()
  def available?,
    do: Code.ensure_loaded?(options_module()) and Code.ensure_loaded?(component_module())

  @doc "Whether `options/2` found any method to offer."
  @spec any?(struct() | nil) :: boolean()
  def any?(nil), do: false
  def any?(options), do: options_module().any?(options)

  defp options_module, do: Module.concat([PhoenixKit, SignInOptions])
  defp component_module, do: Module.concat([PhoenixKitWeb, Components, SignInOptions])

  attr :options, :any, required: true, doc: "from `options/2`"
  attr :current_locale, :string, default: nil

  @doc """
  The block: a heading, core's grid of methods with its "or" divider, and a link
  to the password form. Renders nothing when no method is on.
  """
  def sign_in_options(assigns) do
    assigns =
      assigns
      |> assign(:locale_assigns, %{current_locale: assigns.current_locale})
      # The page's own path, never a request value, so it is always local.
      |> assign(
        :return_to,
        Helpers.page_path(%{current_locale: assigns.current_locale}, "/checkout")
      )
      |> assign(:show?, any?(assigns.options))

    ~H"""
    <div :if={@show?} id="checkout-sign-in" class="mb-6">
      <h2 class="text-lg font-semibold">{gettext("Already have an account?")}</h2>
      <p class="text-sm text-base-content/70 mb-3">
        {gettext("Sign in to check out with your account, or continue as a guest below.")}
      </p>

      {apply(component_module(), :sign_in_options, [
        %{
          __changed__: nil,
          options: @options,
          return_to: @return_to,
          links: :href,
          carried_email: nil,
          id: "checkout-sign-in-methods",
          remember_me_selector: nil,
          suggestions: false
        }
      ])}

      <div class="text-center text-sm -mt-2">
        <.link
          id="checkout-sign-in-password"
          href={
            Helpers.page_path(@locale_assigns, "/users/log-in") <>
              Routes.return_to_query(@return_to)
          }
          class="font-semibold text-primary hover:underline"
        >
          <Icon.icon name="hero-arrow-right-on-rectangle" class="w-4 h-4 inline" />
          {gettext("Log in with your email and password")}
        </.link>
      </div>
    </div>
    """
  end
end
