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
  Validates and encodes a request in the caller's process.

  Returns the method name and the JSON object without its opening brace, so that the
  client can prepend `@extra` cheaply with `with_extra/2`. Keys may be atoms;
  `"@type"` is required.
  """
  @spec prepare(map()) :: {:ok, String.t(), binary()} | {:error, {:invalid_request, term()}}
  def prepare(request) when is_map(request) do
    request = Map.new(request, fn {key, value} -> {to_string(key), value} end)

    with {:ok, type} <- request_type(request),
         {:ok, "{" <> body} <- encode(request |> Map.put("@type", type) |> Map.delete("@extra")) do
      {:ok, type, body}
    end
  end

  def prepare(other), do: {:error, {:invalid_request, {:not_a_map, other}}}

  @doc "Builds the final JSON of a prepared request with the given `@extra`."
  @spec with_extra(binary(), integer()) :: iodata()
  def with_extra(body, extra), do: [~s({"@extra":), Integer.to_string(extra), ?, | body]

  @doc "Builds the final JSON of a prepared request without `@extra`."
  @spec without_extra(binary()) :: iodata()
  def without_extra(body), do: [?{ | body]

  defp request_type(%{"@type" => type}) when is_binary(type) and type != "", do: {:ok, type}

  defp request_type(%{"@type" => type}) when is_atom(type) and type not in [nil, true, false],
    do: {:ok, Atom.to_string(type)}

  defp request_type(_), do: {:error, {:invalid_request, :missing_type}}

  defp encode(request) do
    case Jason.encode(request) do
      {:ok, json} -> {:ok, json}
      {:error, error} -> {:error, {:invalid_request, error}}
    end
  end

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
