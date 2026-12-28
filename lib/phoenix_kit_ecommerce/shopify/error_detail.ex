defmodule PhoenixKitEcommerce.Shopify.ErrorDetail do
  @moduledoc """
  What a failed Shopify request or sync may be written down as: the class of
  the error, for a log line, a job's error or a stored progress record.

  An error term can carry what was being sent or received, credentials among
  them. So only names and numbers are written: no string, list or map from the
  term, apart from the few values this module knows to hold none. The sentence
  an operator reads is the page's, in the viewer's language.
  """

  @doc "The class of `reason`."
  @spec describe(term()) :: String.t()
  def describe(%Ecto.Changeset{errors: errors}) do
    fields = errors |> Keyword.keys() |> Enum.uniq() |> Enum.sort()
    "Ecto.Changeset (" <> Enum.map_join(fields, ", ", &Atom.to_string/1) <> ")"
  end

  # The two currencies are what the operator has to act on.
  def describe({:currency_mismatch, shop, base}),
    do: "{:currency_mismatch, " <> currency(shop) <> ", " <> currency(base) <> "}"

  def describe(%module{reason: reason}), do: inspect(module) <> " " <> describe(reason)
  def describe(%module{}), do: inspect(module)
  def describe(reason) when is_atom(reason) or is_number(reason), do: inspect(reason)

  def describe(reason) when is_tuple(reason),
    do: "{" <> Enum.map_join(Tuple.to_list(reason), ", ", &describe/1) <> "}"

  def describe(_value), do: "…"

  @doc """
  What was raised, thrown or exited, as a term for `describe/1`: an exception
  keeps its module and loses its message.
  """
  @spec failure(:error | :exit | :throw, term(), Exception.stacktrace()) :: tuple()
  def failure(:error, value, stacktrace),
    do: {:crashed, Exception.normalize(:error, value, stacktrace).__struct__}

  def failure(kind, value, _stacktrace), do: {kind, value}

  @doc "`stacktrace` as text, with each call's arity in place of its arguments."
  @spec format_stacktrace(Exception.stacktrace()) :: String.t()
  def format_stacktrace(stacktrace) do
    stacktrace
    |> Enum.map(fn
      {module, function, arguments, info} when is_list(arguments) ->
        {module, function, length(arguments), info}

      {function, arguments, info} when is_list(arguments) ->
        {function, length(arguments), info}

      frame ->
        frame
    end)
    |> Exception.format_stacktrace()
  end

  @doc "A task's exit reason: its class and, when it has one, the stacktrace."
  @spec describe_exit(term()) :: String.t()
  def describe_exit({reason, [{_, _, _, _} | _] = stacktrace}),
    do: describe(reason) <> "\n" <> format_stacktrace(stacktrace)

  def describe_exit(reason), do: describe(reason)

  defp currency(code) when is_binary(code) do
    if code =~ ~r/\A[A-Z]{3}\z/, do: inspect(code), else: "…"
  end

  defp currency(_code), do: "…"
end
