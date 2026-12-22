defmodule PhoenixKitEcommerce.Web.OrderAccountController do
  @moduledoc """
  The page behind the link a guest gets after checkout: every guest under
  `shop_guest_account_mode: "always"`, one who ticked "Create an account" under
  `"opt_in"` (`PhoenixKitEcommerce.GuestAccountClaim`).

  GET shows a card and changes nothing (mail scanners follow links); POST,
  through the browser pipeline's CSRF check, uses the link: the account is made
  or found, the order attached to it, and the buyer signed in on their orders.
  A link that is unknown, used, expired, or that the address's account must not
  be given to, ends on the sign-in page with a notice that is the same for all
  of them. Two answers differ, both only to the holder of a good token: the
  link of an order attached without it (`GuestOrderAttach`) says the order is
  already in the account, and a confirmed account that somebody else may be
  able to enter is asked to reset its password first.
  """

  use PhoenixKitEcommerce.Web, :controller

  # The web analytics module is optional: the page marks itself as
  # not-to-be-tracked only when the installed version has the API for it.
  @compile {:no_warn_undefined, PhoenixKitWebAnalytics.Plug}

  alias PhoenixKit.Users.Auth
  alias PhoenixKitEcommerce.GuestAccountClaim
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Web.OrderAccountHTML
  alias PhoenixKitWeb.Users.Auth, as: UserAuth

  plug :put_view, html: OrderAccountHTML
  plug :privacy_headers
  plug :skip_analytics

  @doc "GET: the card. Reads only."
  def show(conn, %{"order_uuid" => order_uuid, "token" => token}) do
    case GuestAccountClaim.peek(order_uuid, token) do
      {:ok, order} ->
        put_locale(order)

        render(conn, :card,
          order_number: order.order_number,
          action: GuestAccountClaim.path(order_uuid, token),
          page_title: gettext("Create your account")
        )

      {:error, :invalid} ->
        dead_link(conn, order_uuid, token)
    end
  end

  @doc "POST: uses the link, then signs the buyer in."
  def create(conn, %{"order_uuid" => order_uuid, "token" => token}) do
    case GuestAccountClaim.redeem(order_uuid, token) do
      {:ok, user, order} ->
        put_locale(order)

        conn
        |> put_session(:user_return_to, Routes.path("/dashboard/orders"))
        |> put_flash(:info, gettext("Your account is ready and this order is in it."))
        |> UserAuth.log_in_user(user, UserAuth.remember_me_params())

      {:error, :reset_required} ->
        reset_first(conn, order_uuid, token)

      {:error, _reason} ->
        dead_link(conn, order_uuid, token)
    end
  end

  def create(conn, _params), do: unavailable(conn)

  # Only the holder of the link's own token learns where its order went.
  defp dead_link(conn, order_uuid, token) do
    case GuestAccountClaim.attached_without_link(order_uuid, token) do
      {:ok, order} -> already_in_account(conn, order)
      :error -> unavailable(conn)
    end
  end

  defp already_in_account(conn, order) do
    put_locale(order)
    orders = Routes.path("/dashboard/orders")
    conn = put_flash(conn, :info, gettext("This order is already in your account."))

    if signed_in_as?(conn, order.user_uuid) do
      redirect(conn, to: orders)
    else
      conn
      |> put_session(:user_return_to, orders)
      |> redirect(to: Routes.path("/users/log-in"))
    end
  end

  # Only reached with a good link, so the buyer may be told of the account. The
  # link is still live. Core's reset page turns a signed-in visitor away, so
  # they are told on their orders instead.
  defp reset_first(conn, order_uuid, token) do
    with {:ok, order} <- GuestAccountClaim.peek(order_uuid, token), do: put_locale(order)

    signed_in? = not is_nil(get_session(conn, :user_token))
    target = if signed_in?, do: "/dashboard/orders", else: "/users/reset-password"
    told = reset_first_message(PhoenixKitEcommerce.attach_guest_orders?())

    told =
      if signed_in?,
        do: told <> " " <> gettext("Sign out first: the reset page is for signed-out visitors."),
        else: told

    conn
    |> put_flash(:info, told)
    |> redirect(to: Routes.path(target))
  end

  # With attaching on, the reset is a proof and the order follows by itself;
  # otherwise only the link brings it.
  defp reset_first_message(true) do
    gettext(
      "Your order is placed. To keep your account safe it was not added yet: reset the account's password and it is added by itself. A reset is not enough while the account has a passkey, a linked social sign-in or an API key."
    )
  end

  defp reset_first_message(false) do
    gettext(
      "Your order is placed. To keep your account safe it was not added yet: reset the account's password, then open the link from the email again while it still works. A reset is not enough while the account has a passkey, a linked social sign-in or an API key."
    )
  end

  defp signed_in_as?(conn, user_uuid) do
    with token when is_binary(token) <- get_session(conn, :user_token),
         %{uuid: ^user_uuid} <- Auth.get_user_by_session_token(token) do
      true
    else
      _ -> false
    end
  end

  # One answer for every refusal, so the page says nothing about the address.
  defp unavailable(conn) do
    put_locale(nil)

    conn
    |> put_flash(:error, gettext("This link is no longer valid. Your order is placed."))
    |> redirect(to: Routes.path("/users/log-in"))
  end

  defp put_locale(%{metadata: %{"checkout_language" => language}}), do: put_locale(language)
  defp put_locale(language) when is_binary(language), do: Helpers.put_content_locale(language)

  defp put_locale(_none),
    do: Helpers.put_content_locale(PhoenixKitEcommerce.get_default_language())

  # The link is a credential: the page must not be recorded as a page view.
  defp skip_analytics(conn, _opts) do
    if Code.ensure_loaded?(PhoenixKitWebAnalytics.Plug) and
         function_exported?(PhoenixKitWebAnalytics.Plug, :skip, 1),
       do: PhoenixKitWebAnalytics.Plug.skip(conn),
       else: conn
  end

  defp privacy_headers(conn, _opts) do
    conn
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-robots-tag", "noindex, nofollow")
  end
end
