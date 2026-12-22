defmodule PhoenixKitEcommerce.CoreEmailProof do
  @moduledoc """
  Core's record that the holder of an account proved its email address
  (`PhoenixKit.Users.Auth.email_proven?/2`), asked in one place because an
  older core does not have it. There, `available?/0` is false and nothing is
  proven.

  `config :phoenix_kit_ecommerce, :core_email_proof, false` makes a newer core
  read as an older one (the tests do).
  """

  import Ecto.Query, warn: false

  alias PhoenixKit.API.Keys.Key
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.User

  # Core is called through `apply/3`: these functions are missing from the
  # oldest core this package takes.

  @doc "Whether the installed core records proofs of an email address."
  @spec available?() :: boolean()
  def available? do
    Application.get_env(:phoenix_kit_ecommerce, :core_email_proof, true) != false and
      Code.ensure_loaded?(Auth) and function_exported?(Auth, :email_proven?, 2) and
      function_exported?(Auth, :email_proof, 1)
  end

  @doc """
  Core's `email_proven?/2`: by default true only for a confirmed account whose
  current address has an exclusive proof by a method stronger than the
  confirmation link. False on an older core.
  """
  @spec proven?(term(), keyword()) :: boolean()
  def proven?(user, opts \\ [])
  def proven?(%User{} = user, opts), do: available?() and core(:email_proven?, [user, opts])
  def proven?(_user, _opts), do: false

  @doc "When the holder of `user` proved the address, or `nil` if `proven?/1` is false."
  @spec proven_at(term()) :: DateTime.t() | nil
  def proven_at(user) do
    if proven?(user), do: core(:email_proof, [user]).at
  end

  @doc "When the proof core holds for `user` was made, whatever it is worth, or `nil`."
  @spec recorded_at(term()) :: DateTime.t() | nil
  def recorded_at(%User{} = user) do
    if available?(), do: with(%{at: at} <- core(:email_proof, [user]), do: at)
  end

  def recorded_at(_user), do: nil

  @doc """
  Whether nobody but the holder of the address has a way into the account, by
  any method of proof, the confirmation link included.
  """
  @spec exclusive?(term()) :: boolean()
  def exclusive?(user),
    do: available?() and proven?(user, methods: core(:email_proof_methods, []))

  @doc """
  Confirms `user` on a proof from outside core's own sign-in pages (the mailed
  claim link), recorded as `"external_proof"` where core records proofs.
  Ends every way into an unconfirmed account; a confirmed one keeps them.
  """
  @spec confirm(struct()) :: {:ok, struct()} | {:error, term()}
  def confirm(%User{} = user) do
    if available?(),
      do: core(:confirm_user_from_external_proof, [user, [method: "external_proof"]]),
      else: Auth.confirm_user_from_external_proof(user)
  end

  @doc """
  Ends every way into a confirmed account (password, sessions, passkeys, linked
  sign-ins and chat, personal keys and connections, modules' ways in) and
  records the use of the claim link as an exclusive proof. Only on a core with
  proofs, and only once the person has asked for it.
  """
  @spec reset(struct()) :: {:ok, struct()} | {:error, term()}
  def reset(%User{} = user) do
    core(:confirm_user_from_external_proof, [
      user,
      [method: "external_proof", reset_credentials: true]
    ])
  end

  @doc """
  Whether the account has a live key that `reset/1` keeps: one made in its name
  for an integration, not a personal key or a connection. The account would
  stay non-exclusive, so asking first saves ending everything for nothing.
  Core has no public question for this, so its key table is read.
  """
  @spec lasting_key?(struct()) :: boolean()
  def lasting_key?(%User{uuid: uuid}) do
    now = DateTime.utc_now()

    Key
    |> where([k], k.user_uuid == ^uuid and k.personal == false and is_nil(k.oauth_grant_uuid))
    |> where([k], is_nil(k.revoked_at) or k.revoked_at > ^now)
    |> where([k], is_nil(k.expires_at) or k.expires_at > ^now)
    |> PhoenixKit.RepoHelper.repo().exists?()
  end

  defp core(function, arguments), do: apply(Auth, function, arguments)
end
