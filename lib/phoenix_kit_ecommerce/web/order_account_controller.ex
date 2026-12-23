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
  able to enter gets a card asking to reset its password first.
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

  @doc """
  POST: uses the link, then signs the buyer in. With `reset_credentials` and a
  ticked `confirm`, ends every other way into the account first.
  """
  def create(
        conn,
        %{"order_uuid" => order_uuid, "token" => token, "reset_credentials" => "true"} = params
      ) do
    if params["confirm"] == "true" do
      result = GuestAccountClaim.reset_and_redeem(order_uuid, token)
      finish(conn, order_uuid, token, result, true)
    else
      reset_first(conn, order_uuid, token)
    end
  end

  def create(conn, %{"order_uuid" => order_uuid, "token" => token}),
    do: finish(conn, order_uuid, token, GuestAccountClaim.redeem(order_uuid, token), false)

  def create(conn, _params), do: unavailable(conn)

  # `reset?`: the buyer asked for the full reset.
  defp finish(conn, order_uuid, token, result, reset?) do
    case result do
      {:ok, user, order} ->
        put_locale(order)

        conn
        |> put_session(:user_return_to, Routes.path("/dashboard/orders"))
        |> put_flash(:info, gettext("Your account is ready and this order is in it."))
        |> UserAuth.log_in_user(user, UserAuth.remember_me_params())

      {:error, :reset_required} ->
        reset_first(conn, order_uuid, token)

      {:error, :blocked} ->
        reset_first(conn, order_uuid, token)

      {:error, :busy} ->
        try_again(conn, order_uuid, token, reset?)

      {:error, :reset_not_enough} ->
        reset_not_enough(conn, order_uuid, token)

      {:error, _reason} ->
        dead_link(conn, order_uuid, token, reset?)
    end
  end

  # Billing was busy with the order: nothing was written and the link is good.
  defp try_again(conn, order_uuid, token, reset?) do
    case GuestAccountClaim.peek(order_uuid, token) do
      {:ok, order} ->
        put_locale(order)

        render(conn, :card,
          order_number: order.order_number,
          action: GuestAccountClaim.path(order_uuid, token),
          busy?: true,
          page_title: gettext("Create your account")
        )

      {:error, :invalid} ->
        dead_link(conn, order_uuid, token, reset?)
    end
  end

  # Only the holder of the link's own token learns where its order went.
  defp dead_link(conn, order_uuid, token, reset? \\ false) do
    case GuestAccountClaim.attached_order(order_uuid, token) do
      {:ok, order} -> already_in_account(conn, order, reset?)
      :error -> unavailable(conn)
    end
  end

  defp already_in_account(conn, order, reset?) do
    put_locale(order)
    orders = Routes.path("/dashboard/orders")
    conn = put_flash(conn, :info, already_message(reset?))

    if signed_in_as?(conn, order.user_uuid) do
      redirect(conn, to: orders)
    else
      conn
      |> put_session(:user_return_to, orders)
      |> redirect(to: Routes.path("/users/log-in"))
    end
  end

  # After a full reset this is a second submit, and the browser dropped the
  # first answer with its session: the buyer has no password to log in with.
  defp already_message(false), do: gettext("This order is already in your account.")

  defp already_message(true),
    do:
      gettext(
        "This order is already in your account. If the reset removed your password, set a new one by email."
      )

  # The account was reset, which signed it out: say what is gone, offer nothing.
  # Unless another request of the same buyer added the order meanwhile.
  defp reset_not_enough(conn, order_uuid, token) do
    case GuestAccountClaim.attached_order(order_uuid, token) do
      {:ok, order} -> already_in_account(conn, order, true)
      :error -> order_not_added(conn, order_uuid, token)
    end
  end

  defp order_not_added(conn, order_uuid, token) do
    case GuestAccountClaim.peek(order_uuid, token) do
      {:ok, order} -> put_locale(order)
      {:error, :invalid} -> put_locale(nil)
    end

    conn
    |> put_flash(
      :error,
      gettext(
        "Your account was reset: its password and other ways to sign in were removed, but the order was not added to it. Reset the password by email to set a new one. If the order still does not appear, contact the shop."
      )
    )
    |> redirect(to: Routes.path("/users/log-in"))
  end

  # Only reached with a good link, so the buyer may be told of the account. The
  # link is still live.
  defp reset_first(conn, order_uuid, token) do
    case GuestAccountClaim.peek(order_uuid, token) do
      {:ok, order} ->
        put_locale(order)

        render(conn, :reset_required,
          order_number: order.order_number,
          action: GuestAccountClaim.path(order_uuid, token),
          reset_offer: GuestAccountClaim.reset_offer(order),
          attach_on?: PhoenixKitEcommerce.attach_guest_orders?(),
          signed_in?: not is_nil(signed_in_user(conn)),
          reset_path: Routes.path("/users/reset-password"),
          shop_path: Routes.path("/shop"),
          page_title: gettext("Reset the password to add this order")
        )

      {:error, :invalid} ->
        unavailable(conn)
    end
  end

  defp signed_in_as?(conn, user_uuid), do: match?(%{uuid: ^user_uuid}, signed_in_user(conn))

  # Read from the token, not from its presence: the cookie outlives a session
  # that has ended.
  defp signed_in_user(conn) do
    case get_session(conn, :user_token) do
      token when is_binary(token) -> Auth.get_user_by_session_token(token)
      _none -> nil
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
