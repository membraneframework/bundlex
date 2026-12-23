defmodule Bundlex.Output do
  @moduledoc false

  @spec info(String.t()) :: :ok
  def info(msg) do
    Mix.shell().info("Bundlex: " <> msg)
  end

  @spec warn(String.t()) :: :ok
  def warn(msg) do
    IO.warn("Bundlex: " <> msg, [])
  end

  @spec raise(binary()) :: no_return()
  def raise(msg) do
    Mix.raise("Bundlex: " <> msg)
  end

  @spec format_exception(Exception.t()) :: String.t()
  def format_exception(exception) do
    Exception.format(:error, exception)
    |> String.trim()
    |> String.replace(~r/^/m, "\t")
  end
end
