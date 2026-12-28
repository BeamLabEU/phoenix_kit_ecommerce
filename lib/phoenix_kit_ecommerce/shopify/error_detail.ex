defmodule PhoenixKitEcommerce.Shopify.ErrorDetail do
  @moduledoc """
  What a failed Shopify request or sync may be written down as: the class of
  the error, for a log line, a job's error or a stored progress record.

  An error term can carry what was being sent or received, credentials among
  them. So only names and numbers are written: no string, list or map from the
  term, apart from the few values this module knows to hold none. The sentence
  an operator reads is the page's, in the viewer's language.
  """

  # A description is written while something is already failing, so none of
  # these may fail themselves.
  @unknown "unknown error"

  @doc "The class of `reason`."
  @spec describe(term()) :: String.t()
  def describe(reason) do
    class(reason)
  catch
    _, _ -> @unknown
  end

  @doc """
  What was raised, thrown or exited, as a term for `describe/1`: an exception
  keeps its module and loses its message.
  """
  @spec failure(:error | :exit | :throw, term(), Exception.stacktrace()) :: tuple()
  def failure(:error, value, stacktrace) do
    {:crashed, Exception.normalize(:error, value, stacktrace).__struct__}
  catch
    _, _ -> {:crashed, ErlangError}
  end

  def failure(kind, value, _stacktrace), do: {kind, value}

  @doc "`stacktrace` as text, with each call's arity in place of its arguments."
  @spec format_stacktrace(Exception.stacktrace()) :: String.t()
  def format_stacktrace(stacktrace) do
    stacktrace
    |> Enum.map(&without_arguments/1)
    |> Exception.format_stacktrace()
  catch
    _, _ -> "(stacktrace unavailable)\n"
  end

  @doc "A task's exit reason: its class and, when it has one, the stacktrace."
  @spec describe_exit(term()) :: String.t()
  def describe_exit({reason, [{_, _, _, _} | _] = stacktrace}),
    do: describe(reason) <> "\n" <> format_stacktrace(stacktrace)

  def describe_exit(reason), do: describe(reason)

  defp without_arguments({module, function, arguments, info}) when is_list(arguments),
    do: {module, function, length(arguments), info}

  defp without_arguments({function, arguments, info}) when is_list(arguments),
    do: {function, length(arguments), info}

  defp without_arguments(frame), do: frame

  defp class(%Ecto.Changeset{errors: errors}) do
    fields = errors |> Keyword.keys() |> Enum.uniq() |> Enum.sort()
    named = Enum.map_join(fields, ", ", &field_class(&1, Keyword.get_values(errors, &1)))
    "Ecto.Changeset (" <> named <> ")"
  end

  # The two currencies are what the operator has to act on.
  defp class({:currency_mismatch, shop, base}),
    do: "{:currency_mismatch, " <> currency(shop) <> ", " <> currency(base) <> "}"

  # The downloader's own sentence, admitted by its shape: the size is what the
  # operator acts on.
  defp class({:file_too_large, text}) when is_binary(text) do
    if text =~ ~r/\A[0-9.]+ MB exceeds limit of [0-9.]+ MB\z/,
      do: "{:file_too_large, " <> inspect(text) <> "}",
      else: "{:file_too_large, …}"
  end

  defp class(%module{reason: reason}), do: inspect(module) <> " " <> class(reason)
  defp class(%module{}), do: inspect(module)
  defp class(reason) when is_atom(reason) or is_number(reason), do: inspect(reason)

  defp class(reason) when is_tuple(reason),
    do: "{" <> Enum.map_join(Tuple.to_list(reason), ", ", &class/1) <> "}"

  defp class(_value), do: "…"

  # A field and the checks it failed: atoms from the code, never a value or a
  # message.
  defp field_class(field, errors) do
    case errors |> Enum.flat_map(&failed_checks/1) |> Enum.uniq() do
      [] -> Atom.to_string(field)
      checks -> Atom.to_string(field) <> ": " <> Enum.join(checks, "/")
    end
  end

  defp failed_checks({_message, opts}) when is_list(opts) do
    for key <- [:validation, :constraint],
        check <- [Keyword.get(opts, key)],
        is_atom(check) and not is_nil(check),
        do: Atom.to_string(check)
  end

  defp failed_checks(_error), do: []

  defp currency(code) when is_binary(code) do
    if code =~ ~r/\A[A-Z]{3}\z/, do: inspect(code), else: "…"
  end

  defp currency(_code), do: "…"
end
