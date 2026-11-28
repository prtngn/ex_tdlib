defmodule ExTDLib.TL do
  @moduledoc """
  A small parser for TDLib's `td_api.tl` schema.

  It understands the subset of the TL language that `td_api.tl` uses:
  combinator declarations (`name field:type ... = Result;`), the
  `---functions---` separator and `//@` documentation comments.
  Built-in declarations (`double ? = Double;`, `vector {t:Type} ...`) are skipped.
  """

  @type tl_type :: String.t() | {:vector, tl_type()}

  @type combinator :: %{
          name: String.t(),
          kind: :object | :function,
          fields: [{String.t(), tl_type()}],
          result: String.t(),
          description: String.t() | nil
        }

  @builtin ~w(double string int32 int53 int64 bytes boolFalse boolTrue vector)

  @doc "Parses the text of a `td_api.tl` file into a list of combinators."
  @spec parse(String.t()) :: [combinator()]
  def parse(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.reduce({:object, [], []}, &parse_line/2)
    |> then(fn {_kind, _doc, acc} -> Enum.reverse(acc) end)
  end

  defp parse_line(line, {kind, doc, acc}) do
    line = String.trim(line)

    cond do
      line == "---functions---" ->
        {:function, [], acc}

      line == "---types---" ->
        {:object, [], acc}

      String.starts_with?(line, "//") ->
        {kind, [line | doc], acc}

      line == "" ->
        {kind, doc, acc}

      true ->
        case parse_declaration(line, kind, Enum.reverse(doc)) do
          nil -> {kind, [], acc}
          combinator -> {kind, [], [combinator | acc]}
        end
    end
  end

  defp parse_declaration(line, kind, doc) do
    with [lhs, rhs] <- String.split(line, "=", parts: 2),
         [name | fields] <- String.split(lhs, " ", trim: true),
         false <- name in @builtin,
         false <- Enum.any?(fields, &(&1 == "?")) do
      %{
        name: name,
        kind: kind,
        fields: Enum.map(fields, &parse_field/1),
        result: rhs |> String.trim() |> String.trim_trailing(";") |> String.trim(),
        description: description(doc)
      }
    else
      _ -> nil
    end
  end

  defp parse_field(field) do
    [name, type] = String.split(field, ":", parts: 2)
    {name, parse_type(type)}
  end

  @doc false
  def parse_type("vector<" <> rest) do
    if String.ends_with?(rest, ">") do
      {:vector, rest |> binary_part(0, byte_size(rest) - 1) |> parse_type()}
    else
      raise ArgumentError, "malformed TL type: vector<#{rest}"
    end
  end

  def parse_type(type), do: type

  defp description(doc) do
    doc
    |> Enum.map(&String.trim_leading(&1, "//"))
    |> Enum.join(" ")
    |> then(fn text ->
      case Regex.run(~r/@description\s+(.*?)(?=\s@\w|$)/s, text) do
        [_, desc] -> String.trim(desc)
        _ -> nil
      end
    end)
  end
end
