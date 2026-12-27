defmodule PhoenixKitEcommerce.Web.Components.CheckoutSignIn do
  @moduledoc """
  The ways in a guest is offered at checkout: a heading, a link to the password
  form, and, when the site has any on, the other sign-in methods, each carrying
  a `return_to` that brings the buyer back to the checkout.

  The shop decides nothing about which other methods exist. Core's
  `PhoenixKit.SignInOptions.for_page/2` makes the list (passkey, magic link, QR
  code, OAuth providers and the methods enabled modules add through
  `PhoenixKit.SignInMethod`) and
  `PhoenixKitWeb.Components.SignInOptions.sign_in_options/1` draws the same block
  as the log-in page, so a method core or a module adds later appears here with
  no change. The passkey is a LiveComponent of core's that answers its own
  events: the checkout defines no `handle_event` for it.

  The password link is always there for a guest: a site where the password is
  the only way in must still offer it.

  Nothing here proves who anyone is, creates an account or touches the cart.
  A button is a link to core's own page or controller, which runs its own flow
  and ends in `PhoenixKitWeb.Users.Auth.log_in_user/4`; that call also merges the
  guest's session cart into the signed-in user's cart, for every kind of method.

  ## Older core

  `PhoenixKit.SignInOptions` first shipped in 3.14.0, below this package's
  core floor, so it is always there. The guard stays: on a core without it only the password link is drawn (the guest
  notice stays as it was) and the checkout never calls a missing function;
  `@compile {:no_warn_undefined, …}` keeps the package warning-free against
  either core, as for the other optional integrations.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  alias PhoenixKit.SignInOptions
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitWeb.Components.Core.Icon
  alias PhoenixKitWeb.Components.SignInOptions, as: SignInBlock

  @compile {:no_warn_undefined, [SignInOptions, SignInBlock]}

  @doc """
  The options for a guest's checkout socket, or `nil` for a signed-in buyer
  (who has nothing to sign in to) and on a core without `PhoenixKit.SignInOptions`.

  Call it from `mount/3`: core reads the visitor's address there only, and
  rate-limits the passkey on it.
  """
  @spec options(Phoenix.LiveView.Socket.t(), boolean()) :: struct() | nil
  def options(_socket, false), do: nil

  def options(socket, true) do
    if available?(), do: SignInOptions.for_page(:login, socket: socket)
  end

  # Removable once the core floor in `mix.exs` includes `PhoenixKit.SignInOptions`:
  # then `available?/0`, the `nil` branches here and the older-core test go.
  @doc "Whether the installed core has `PhoenixKit.SignInOptions` and its component."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(SignInOptions) and Code.ensure_loaded?(SignInBlock)

  @doc "Whether `options/2` found any method to offer."
  @spec any?(struct() | nil) :: boolean()
  def any?(nil), do: false
  def any?(options), do: SignInOptions.any?(options)

  attr :options, :any, required: true, doc: "from `options/2`"
  attr :current_locale, :string, default: nil

  @doc """
  The block for a guest: a heading, core's grid of methods with its "or"
  divider (only when one is on), and a link to the password form.
  """
  def sign_in_options(assigns) do
    assigns =
      assigns
      # The page's own path, never a request value, so it is always local.
      |> assign(:return_to, Helpers.page_path(assigns, "/checkout"))
      |> assign(:grid?, any?(assigns.options))

    ~H"""
    <div id="checkout-sign-in" class="mb-6">
      <h2 class="text-lg font-semibold">{gettext("Already have an account?")}</h2>
      <p class="text-sm text-base-content/70 mb-3">
        {gettext("Sign in to check out with your account, or continue as a guest below.")}
      </p>

      <SignInBlock.sign_in_options
        :if={@grid?}
        options={@options}
        return_to={@return_to}
        id="checkout-sign-in-methods"
      />

      <div class={["text-center text-sm", @grid? && "-mt-2"]}>
        <.link
          id="checkout-sign-in-password"
          href={Helpers.page_path(assigns, "/users/log-in") <> Routes.return_to_query(@return_to)}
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
