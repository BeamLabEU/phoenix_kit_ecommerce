defmodule PhoenixKitEcommerce.Web.Components.CheckoutSignIn do
  @moduledoc """
  The ways in a guest is offered at checkout: the methods core has switched on
  for this site, in the block core's own sign-in page draws
  (`PhoenixKitWeb.Components.AuthMethods`), each one carrying a `return_to`
  that brings the buyer back to the checkout.

  Nothing here proves who anyone is, creates an account or touches the cart.
  A button is a plain link to core's own page or controller, which runs its own
  flow and ends in `PhoenixKitWeb.Users.Auth.log_in_user/4`; that call also
  merges the guest's session cart into the signed-in user's cart, for every
  kind of method (an OAuth redirect, a module's multi-request controller flow,
  a magic link opened in another tab, a QR hand-off). The shop re-implements
  none of it.

  ## What is offered

  Core has no single reader of "the methods on for this site" and no component
  for the magic-link and QR buttons (its login page builds both inline), so
  `options/2` asks core's public readers one by one and the two buttons are
  drawn here, with the same markup as the login page's:

    * magic link: `PhoenixKitWeb.Users.Auth.magic_link_login_enabled?/0`
    * QR code: `PhoenixKit.Users.QrLogin.enabled?/0`
    * OAuth providers: `PhoenixKit.Users.OAuthAvailability.configured_providers_cached/0`
      (buttons: core's `OAuthButtons.provider_links/1`)
    * the methods modules add: `PhoenixKit.SignInMethod.for_socket(:login, socket)`
      (only enabled modules; buttons: core's `AuthMethods.sign_in_method_links/1`;
      the checkout has no per-method code, so a module's method appears with no
      change here)

  A built-in method core adds later will NOT appear here until it is added
  to `options/2`; a passkey is not offered at all, because its button is a
  hook whose events only the sign-in LiveView answers. Both go away once core
  exposes one function for the enabled built-ins and one component for the
  whole grid.

  Every reader fails closed: one that raises or exits offers nothing.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitEcommerce.Gettext

  alias PhoenixKit.SignInMethod
  alias PhoenixKit.Users.OAuthAvailability
  alias PhoenixKit.Users.QrLogin
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitWeb.Components.AuthMethods
  alias PhoenixKitWeb.Components.Core.Icon
  alias PhoenixKitWeb.Components.Core.Icons
  alias PhoenixKitWeb.Components.OAuthButtons
  alias PhoenixKitWeb.Users.Auth

  @type t :: %{
          magic_link: boolean(),
          qr_code: boolean(),
          oauth_providers: [atom()],
          module_methods: [SignInMethod.t()]
        }

  @doc """
  The methods on for this site, for a guest's checkout socket, or `nil` for a
  signed-in buyer (who has nothing to sign in to).
  """
  @spec options(Phoenix.LiveView.Socket.t(), boolean()) :: t() | nil
  def options(_socket, false), do: nil

  def options(socket, true) do
    %{
      magic_link: safe(fn -> Auth.magic_link_login_enabled?() end, false) == true,
      qr_code: safe(fn -> QrLogin.enabled?() end, false) == true,
      oauth_providers: safe(fn -> OAuthAvailability.configured_providers_cached() end, []),
      module_methods: safe(fn -> SignInMethod.for_socket(:login, socket) end, [])
    }
  end

  @doc "Whether `options/2` found any method to offer."
  @spec any?(t() | nil) :: boolean()
  def any?(nil), do: false

  def any?(options) do
    options.magic_link or options.qr_code or options.oauth_providers != [] or
      options.module_methods != []
  end

  # A settings-layer failure must not take the checkout down, and a method that
  # cannot be read is not offered.
  defp safe(fun, default) do
    fun.()
  rescue
    _ -> default
  catch
    :exit, _ -> default
  end

  attr :options, :map, required: true, doc: "from `options/2`"
  attr :current_locale, :string, default: nil

  @doc """
  The block: a heading, one button per method that is on, the "or" divider core
  draws under them, and a link to the password form. Renders nothing when no
  method is on.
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

    ~H"""
    <div :if={any?(@options)} id="checkout-sign-in" class="mb-6">
      <h2 class="text-lg font-semibold">{gettext("Already have an account?")}</h2>
      <p class="text-sm text-base-content/70 mb-3">
        {gettext("Sign in to check out with your account, or continue as a guest below.")}
      </p>

      <AuthMethods.auth_methods id="checkout-sign-in-methods">
        <.link
          :if={@options.magic_link}
          id="checkout-sign-in-magic-link"
          href={
            Helpers.page_path(@locale_assigns, "/users/magic-link") <>
              Routes.return_to_query(@return_to)
          }
          class="btn btn-outline w-full gap-2"
        >
          <Icons.icon_email class="w-5 h-5" />
          {gettext("Magic link")}
        </.link>
        <.link
          :if={@options.qr_code}
          id="checkout-sign-in-qr-code"
          href={
            Helpers.page_path(@locale_assigns, "/users/qr-login") <>
              Routes.return_to_query(@return_to)
          }
          class="btn btn-outline w-full gap-2"
        >
          <Icons.icon_qr_code class="w-5 h-5" />
          {gettext("QR code")}
        </.link>
        <OAuthButtons.provider_links providers={@options.oauth_providers} return_to={@return_to} />
        <AuthMethods.sign_in_method_links methods={@options.module_methods} return_to={@return_to} />
      </AuthMethods.auth_methods>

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
