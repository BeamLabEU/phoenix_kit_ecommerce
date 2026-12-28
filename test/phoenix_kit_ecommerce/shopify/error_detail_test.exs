defmodule PhoenixKitEcommerce.Shopify.ErrorDetailTest do
  use ExUnit.Case, async: true

  alias PhoenixKitEcommerce.Shopify.ErrorDetail

  @secret "shpat_fake_secret"

  test "writes the class of an error, never a string, list or map from it" do
    for {term, expected} <- [
          {:rate_limited, ":rate_limited"},
          {{:unexpected_status, 503}, "{:unexpected_status, 503}"},
          {%Req.TransportError{reason: :timeout}, "Req.TransportError :timeout"},
          {%Req.HTTPError{protocol: :http1, reason: {:rejected, "x-token", @secret}},
           "Req.HTTPError {:rejected, …, …}"},
          {%{__struct__: Mint.TransportError, reason: :closed}, "Mint.TransportError :closed"},
          {%RuntimeError{message: @secret}, "RuntimeError"},
          {%KeyError{key: :a, term: %{token: @secret}}, "KeyError"},
          {{:fallback_failed, :forbidden, {:unexpected_body, {:text, 12}}},
           "{:fallback_failed, :forbidden, {:unexpected_body, {:text, 12}}}"},
          {@secret, "…"},
          {~c"shpat_fake_secret", "…"},
          {%{token: @secret}, "…"}
        ] do
      assert ErrorDetail.describe(term) == expected
      refute ErrorDetail.describe(term) =~ @secret
    end
  end

  test "answers for any term, however odd, instead of raising" do
    for term <- [
          %Ecto.Changeset{errors: nil},
          %Ecto.Changeset{errors: [{"title", {"is invalid", []}}]},
          %Ecto.Changeset{errors: :none},
          {:a, [1 | 2]},
          [1 | 2],
          %{__struct__: "not a module"},
          {:file_too_large, <<255>>}
        ] do
      assert is_binary(ErrorDetail.describe(term))
    end

    for reason <- [
          {:boom, [{1, 2, 3, 4}]},
          {:boom, [{String, :upcase, :not_arity, []}]},
          {:boom, [{String, :upcase, 1, []} | :tail]},
          {:boom, [{String, :upcase, [1 | 2], []}]},
          {%Ecto.Changeset{errors: nil}, []}
        ] do
      assert is_binary(ErrorDetail.describe_exit(reason))
    end

    for stacktrace <- [[{1, 2, 3, 4}], [:frame], [{String, :upcase, 1, []} | :tail], :none] do
      assert is_binary(ErrorDetail.format_stacktrace(stacktrace))
    end

    assert {:crashed, _} = ErrorDetail.failure(:error, {:badkey, 1}, :not_a_stacktrace)
  end

  test "keeps what the sync page tells an operator apart: currencies and changeset fields" do
    assert ErrorDetail.describe({:currency_mismatch, "EUR", "USD"}) ==
             ~s({:currency_mismatch, "EUR", "USD"})

    assert ErrorDetail.describe({:currency_mismatch, @secret, "USD"}) ==
             ~s({:currency_mismatch, …, "USD"})

    changeset =
      {%{}, %{title: :string, price: :integer}}
      |> Ecto.Changeset.cast(%{title: 1, price: @secret}, [:title, :price])

    assert ErrorDetail.describe(changeset) == "Ecto.Changeset (price: cast, title: cast)"

    constrained =
      {%{}, %{slug: :string}}
      |> Ecto.Changeset.cast(%{}, [:slug])
      |> Ecto.Changeset.add_error(:slug, "taken: #{@secret}",
        constraint: :unique,
        constraint_name: @secret
      )
      |> Ecto.Changeset.add_error(:slug, @secret)

    assert ErrorDetail.describe(constrained) == "Ecto.Changeset (slug: unique)"
  end

  test "names what was raised, thrown or exited, without its message" do
    assert ErrorDetail.failure(:error, %RuntimeError{message: @secret}, []) ==
             {:crashed, RuntimeError}

    # An Erlang error reaches `catch` as a bare term.
    assert ErrorDetail.failure(:error, {:badkey, @secret}, []) == {:crashed, KeyError}

    assert ErrorDetail.describe(ErrorDetail.failure(:exit, {:boom, @secret}, [])) ==
             "{:exit, {:boom, …}}"
  end

  test "formats a stacktrace with arities in place of arguments" do
    stacktrace = [{String, :upcase, [@secret, :default], [file: ~c"lib/string.ex", line: 1]}]

    formatted = ErrorDetail.format_stacktrace(stacktrace)

    assert formatted =~ "String.upcase/2"
    refute formatted =~ @secret
  end

  test "describes a task's exit without the values in it" do
    stacktrace = [{String, :upcase, [@secret], []}]

    for reason <- [
          {%RuntimeError{message: @secret}, stacktrace},
          {{:badmatch, @secret}, stacktrace},
          {:shutdown, @secret}
        ] do
      refute ErrorDetail.describe_exit(reason) =~ @secret
    end

    assert ErrorDetail.describe_exit({%RuntimeError{message: @secret}, stacktrace}) =~
             "RuntimeError"
  end
end
