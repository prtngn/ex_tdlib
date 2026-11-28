defmodule ExTDLib.Codec do
  @moduledoc """
  JSON encoding and decoding of TDLib objects.

  Objects are plain maps with string keys, exactly as TDLib sends them (`"@type"` names the
  type). Nothing is dropped: objects of types unknown to `ExTDLib.Schema` stay as they are.

  TDLib transmits `int64` values as JSON strings. With `int64: :integer` (the default)
  fields that the schema declares as `int64` (or vectors of `int64`) are converted to
  integers. TDLib accepts both integers and strings for `int64` fields in requests, so no
  conversion is needed on the way in.
  """

  alias ExTDLib.Schema

  @type int64_mode :: :integer | :string

  @doc "Decodes a JSON object received from TDLib."
  @spec decode(binary(), int64_mode()) :: {:ok, map()} | {:error, term()}
  def decode(json, int64 \\ :integer) do
    case Jason.decode(json) do
      {:ok, object} when int64 == :integer -> {:ok, normalize_int64(object)}
      {:ok, object} -> {:ok, object}
      {:error, _} = error -> error
    end
  end

  @doc "Encodes a request to JSON iodata. Atom keys and values are allowed."
  @spec encode!(map()) :: iodata()
  def encode!(request) when is_map(request), do: Jason.encode_to_iodata!(request)

  @doc """
  Converts `int64` fields declared in the schema from strings to integers, recursively.

      iex> ExTDLib.Codec.normalize_int64(%{"@type" => "chatPosition", "order" => "42", "list" => %{"@type" => "chatListMain"}})
      %{"@type" => "chatPosition", "order" => 42, "list" => %{"@type" => "chatListMain"}}
  """
  @spec normalize_int64(term()) :: term()
  def normalize_int64(%{"@type" => type} = object) when is_binary(type) do
    object = Map.new(object, fn {key, value} -> {key, normalize_int64(value)} end)

    Enum.reduce(Schema.int64_fields(type), object, fn {field, kind}, acc ->
      case acc do
        %{^field => value} -> Map.put(acc, field, to_int(value, kind))
        _ -> acc
      end
    end)
  end

  def normalize_int64(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, normalize_int64(v)} end)
  def normalize_int64(list) when is_list(list), do: Enum.map(list, &normalize_int64/1)
  def normalize_int64(other), do: other

  defp to_int(value, :int64) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> value
    end
  end

  defp to_int(values, {:vector, kind}) when is_list(values), do: Enum.map(values, &to_int(&1, kind))
  defp to_int(value, _kind), do: value
end
