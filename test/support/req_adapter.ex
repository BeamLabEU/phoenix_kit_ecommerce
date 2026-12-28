defmodule PhoenixKitEcommerce.Test.ReqAdapter do
  @moduledoc """
  A Req adapter for tests. Unlike `Req.Test` it can answer with any exception,
  or raise. The answer is a function of the request, shared by every process,
  so a test that uses it is `async: false`.
  """

  def answer_with(fun) when is_function(fun, 1) do
    Application.put_env(:phoenix_kit_ecommerce, __MODULE__, fun)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:phoenix_kit_ecommerce, __MODULE__) end)
  end

  def run(request),
    do: {request, Application.fetch_env!(:phoenix_kit_ecommerce, __MODULE__).(request)}
end
