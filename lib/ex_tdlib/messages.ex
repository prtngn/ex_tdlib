defmodule ExTDLib.Messages do
  @moduledoc """
  Batched reading of messages by id.

  Bots cannot call `getChatHistory` (`400 The method is not available to bots`); they read
  history with `getMessages` by message id. Telegram limits this per session to roughly
  300 message ids per 30 seconds (the same for TDLib and other MTProto clients, regardless
  of `api_id` and IP). TDLib waits out short FLOOD_WAITs itself, but for bot sessions the
  threshold is about 8 seconds, so `FLOOD_WAIT_31` reaches the caller as a 429 error.

  `get_by_ids/4` therefore:

    * sends ids in chunks of at most 100 (one `channels.getMessages` per chunk);
    * paces chunks with a sliding window shared by all callers of the same client
      (default 300 ids per 30 s, see `:rate`), so a well-behaved caller never hits 429;
    * on an error stops and returns what was read so far together with the
      `ExTDLib.Error` (its `retry_after` is set for flood errors), so a job queue can
      snooze for `retry_after + 1` seconds and continue from `next_ids`.
  """

  alias ExTDLib.Error

  @chunk 100
  @default_rate {300, 30_000}

  @doc """
  Converts a server message id (as in the Bot API and in links) to a TDLib message id.

      iex> ExTDLib.Messages.from_server_id(14042)
      14724104192
  """
  @spec from_server_id(integer()) :: integer()
  def from_server_id(server_id), do: Bitwise.bsl(server_id, 20)

  @doc """
  Converts a TDLib message id of a server message to the server message id.

      iex> ExTDLib.Messages.to_server_id(14724104192)
      14042
  """
  @spec to_server_id(integer()) :: integer()
  def to_server_id(message_id), do: Bitwise.bsr(message_id, 20)

  @doc """
  Reads messages of `chat_id` by TDLib message ids (use `from_server_id/1` to convert).

  Returns `{:ok, messages}` with one element per id (`nil` for messages that do not exist),
  or `{:error, %ExTDLib.Error{}, %{messages: read_so_far, next_ids: remaining_ids}}`.

  Options:

    * `:rate` — `{ids, window_ms}`, default `{300, 30_000}`; `false` disables pacing;
    * `:chunk_size` — ids per request, default and maximum 100;
    * `:timeout` — per request, default 120 s (TDLib may wait out a FLOOD_WAIT itself);
    * `:max_wait` — the longest pause the pacer may impose before a chunk (default 35 s);
      a longer one returns `{:error, %ExTDLib.Error{code: 429}, ...}` instead of sleeping.
  """
  @spec get_by_ids(ExTDLib.client(), integer(), [integer()], keyword()) ::
          {:ok, [map() | nil]} | {:error, Error.t() | term(), %{messages: list(), next_ids: [integer()]}}
  def get_by_ids(client, chat_id, message_ids, opts \\ []) do
    chunk = opts |> Keyword.get(:chunk_size, @chunk) |> min(@chunk) |> max(1)
    rate = Keyword.get(opts, :rate, @default_rate)
    timeout = Keyword.get(opts, :timeout, 120_000)
    max_wait = Keyword.get(opts, :max_wait, 35_000)

    message_ids
    |> Enum.chunk_every(chunk)
    |> fetch_chunks(client, chat_id, rate, timeout, max_wait, [])
  end

  defp fetch_chunks([], _client, _chat_id, _rate, _timeout, _max_wait, acc) do
    {:ok, acc |> Enum.reverse() |> Enum.concat()}
  end

  defp fetch_chunks([ids | rest] = chunks, client, chat_id, rate, timeout, max_wait, acc) do
    case pace(client, chat_id, length(ids), rate, max_wait) do
      :ok ->
        request = %{"@type" => "getMessages", "chat_id" => chat_id, "message_ids" => ids}

        case ExTDLib.call(client, request, timeout) do
          {:ok, %{"messages" => messages}} ->
            fetch_chunks(rest, client, chat_id, rate, timeout, max_wait, [messages | acc])

          {:error, error} ->
            partial(error, acc, chunks)
        end

      {:error, error} ->
        partial(error, acc, chunks)
    end
  end

  defp partial(error, acc, chunks) do
    {:error, error, %{messages: acc |> Enum.reverse() |> Enum.concat(), next_ids: Enum.concat(chunks)}}
  end

  defp pace(_client, _chat_id, _cost, false, _max_wait), do: :ok

  defp pace(client, _chat_id, cost, {limit, window_ms}, max_wait) do
    case ExTDLib.reserve(client, :get_messages, cost, {limit, window_ms}, max_wait) do
      0 ->
        :ok

      wait when wait <= max_wait ->
        Process.sleep(wait)
        :ok

      wait ->
        seconds = div(wait + 999, 1000)

        {:error, %Error{code: 429, message: "ex_tdlib rate limit: retry after #{seconds}", retry_after: seconds}}
    end
  end
end
