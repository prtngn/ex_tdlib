defmodule ExTDLib.Error do
  @moduledoc """
  An error returned by TDLib (an object of type `error`).

  `retry_after` is filled for flood-control errors (`429 Too Many Requests: retry after N`,
  `FLOOD_WAIT_N`, `SLOWMODE_WAIT_N`, ...) so callers can back off, for example by
  returning `{:snooze, error.retry_after}` from an Oban worker.

  Note that TDLib itself silently waits out short FLOOD_WAITs (under about a minute)
  before answering, so long `call/3` timeouts are needed for history requests.
  """

  defexception [:code, :message, :retry_after]

  @type t :: %__MODULE__{code: integer(), message: String.t(), retry_after: non_neg_integer() | nil}

  @doc "Builds an error from a TDLib `error` object."
  @spec from_object(map()) :: t()
  def from_object(%{"code" => code, "message" => message}) do
    %__MODULE__{code: code, message: message, retry_after: retry_after(message)}
  end

  @doc """
  Extracts the number of seconds to wait from a flood-control error message.

      iex> ExTDLib.Error.retry_after("Too Many Requests: retry after 31")
      31
      iex> ExTDLib.Error.retry_after("FLOOD_WAIT_120")
      120
      iex> ExTDLib.Error.retry_after("PHONE_CODE_INVALID")
      nil
  """
  @spec retry_after(String.t()) :: non_neg_integer() | nil
  def retry_after(message) when is_binary(message) do
    case Regex.run(~r/(?:retry after |_WAIT_)(\d+)/, message) do
      [_, seconds] -> String.to_integer(seconds)
      nil -> nil
    end
  end

  def retry_after(_), do: nil

  @impl true
  def message(%__MODULE__{code: code, message: message}), do: "TDLib error #{code}: #{message}"
end
