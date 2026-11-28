defmodule ExTDLib.Schema do
  @moduledoc """
  The TDLib API schema, compiled from `priv/td_api.tl` of the pinned TDLib version.

  The schema is used to normalise 64-bit integers (TDLib sends `int64` values as JSON
  strings) and to introspect objects and methods. Objects of types missing from the
  schema (for example, when the port binary is newer than this library) are passed
  through untouched as maps.
  """

  @tl_path Path.join([__DIR__, "..", "..", "priv", "td_api.tl"]) |> Path.expand()
  @external_resource @tl_path

  @tdlib_version "1.8.71"
  @tdlib_commit "f10611ee1f03f91ddae8185483a1ccfd3d664668"

  combinators = @tl_path |> File.read!() |> ExTDLib.TL.parse()

  int64_kind = fn
    "int64" -> :int64
    {:vector, "int64"} -> {:vector, :int64}
    {:vector, {:vector, "int64"}} -> {:vector, {:vector, :int64}}
    _ -> nil
  end

  @int64_fields for %{name: name, fields: fields} <- combinators,
                    pairs = for({f, t} <- fields, k = int64_kind.(t), k != nil, do: {f, k}),
                    pairs != [],
                    into: %{},
                    do: {name, pairs}

  @combinators Map.new(combinators, fn c -> {c.name, Map.delete(c, :name)} end)

  @doc "TDLib version the schema was taken from."
  @spec tdlib_version() :: String.t()
  def tdlib_version, do: @tdlib_version

  @doc "TDLib commit the schema was taken from."
  @spec tdlib_commit() :: String.t()
  def tdlib_commit, do: @tdlib_commit

  @doc """
  Returns the description of an object constructor or a method, or `nil` if unknown.

      iex> ExTDLib.Schema.lookup("getMe").result
      "User"
  """
  @spec lookup(String.t()) :: map() | nil
  def lookup(name) when is_binary(name), do: Map.get(@combinators, name)

  @doc "Returns `true` if `name` is a TDLib method (function)."
  @spec method?(String.t()) :: boolean()
  def method?(name), do: match?(%{kind: :function}, lookup(name))

  @doc "Returns `true` if `name` is a TDLib object constructor."
  @spec object?(String.t()) :: boolean()
  def object?(name), do: match?(%{kind: :object}, lookup(name))

  @doc "Names of all methods."
  @spec methods() :: [String.t()]
  def methods, do: for({name, %{kind: :function}} <- @combinators, do: name) |> Enum.sort()

  @doc "Names of all object constructors."
  @spec objects() :: [String.t()]
  def objects, do: for({name, %{kind: :object}} <- @combinators, do: name) |> Enum.sort()

  @doc """
  Fields of the given constructor that hold `int64` values (or vectors of them).

      iex> ExTDLib.Schema.int64_fields("chatPosition")
      [{"order", :int64}]
  """
  @spec int64_fields(String.t()) :: [{String.t(), :int64 | {:vector, term()}}]
  def int64_fields(name) when is_binary(name), do: Map.get(@int64_fields, name, [])
end
