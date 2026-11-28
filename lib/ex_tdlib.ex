defmodule ExTDLib do
  @moduledoc """
  Elixir client for [TDLib](https://github.com/tdlib/td), the Telegram Database Library.

  All clients of a node share one OS process (`tdlib_port`, a small C++ program statically
  linked with TDLib) and therefore one TDLib thread pool. Each client is an Elixir process
  (`ExTDLib.Client`) supervised by the library and registered under a name of your choice.

  ## Starting a client

      {:ok, _pid} =
        ExTDLib.start_client(
          name: {:account, 42},
          api_id: 12345,
          api_hash: System.fetch_env!("TG_API_HASH"),
          database_directory: "/data/tdlib/42",
          database_encryption_key: key_bytes,
          subscribers: [self()]
        )

  Required options:

    * `:name` — any term identifying the client;
    * `:api_id`, `:api_hash` — from https://my.telegram.org;
    * `:database_directory` — directory for the TDLib database (one per account);
    * `:database_encryption_key` — raw bytes (e.g. 32 random bytes) used to encrypt the
      TDLib database. Encryption is mandatory. Keep the key outside of the volume that
      holds the database.

  Other options:

    * `:bot_token` — log in as a bot automatically;
    * `:use_test_dc` (default `false`), `:files_directory`, `:use_file_database`,
      `:use_chat_info_database`, `:use_message_database` (default `true`),
      `:use_secret_chats` (default `false`), `:system_language_code` (`"en"`),
      `:device_model` (`"ExTDLib"`), `:system_version`, `:application_version` — passed to
      `setTdlibParameters`;
    * `:subscribers` — pids that receive events (see below);
    * `:handler` — `{module, arg}` implementing `ExTDLib.Handler`;
    * `:int64` — `:integer` (default) converts `int64` fields that TDLib sends as strings to
      integers, `:string` leaves them as they are.

  ## Events

  Subscribers (`:subscribers` or `subscribe/1`) receive `{:ex_tdlib, name, event}`:

    * `{:update, map}` — every update TDLib sends, including types unknown to this version
      of the library (nothing is dropped);
    * `{:auth_state, atom, map}` — authorization state changes, see `ExTDLib.Auth`;
    * `{:error, method, %ExTDLib.Error{}}` — a request the library sent on its own failed
      (e.g. `setTdlibParameters` with a wrong encryption key);
    * `{:port, :down}` / `{:port, :up}` — the shared port process restarted; the client
      re-attaches by itself and TDLib restores the session.

  ## Requests

  `call/3` sends a request and waits for its response:

      {:ok, %{"@type" => "user"} = me} = ExTDLib.call({:account, 42}, %{"@type" => "getMe"})

      {:error, %ExTDLib.Error{code: 429, retry_after: 31}} =
        ExTDLib.call(client, %{"@type" => "getMessages", "chat_id" => chat_id, "message_ids" => ids})

  Objects are maps with string keys, as in the
  [TDLib API reference](https://core.telegram.org/tdlib/docs/td__api_8h.html).
  """

  alias ExTDLib.{Client, Codec, Error, PortServer}

  @typedoc "A client name given in `:name`, or its pid."
  @type client :: term()

  @type result ::
          {:ok, map()}
          | {:error, Error.t() | :timeout | :port_down | :closed | :not_found | {:invalid_request, term()}}

  @default_timeout 30_000

  @doc "Starts a client under the library's supervisor. See the module doc for options."
  @spec start_client(keyword()) :: DynamicSupervisor.on_start_child()
  def start_client(opts) do
    DynamicSupervisor.start_child(ExTDLib.ClientSupervisor, {Client, opts})
  end

  @doc """
  Closes the TDLib client (its databases are flushed) and stops the process. The session
  stays valid: starting a client with the same directory and key logs in again without
  user interaction. To end the session at Telegram use `ExTDLib.Auth.log_out/1`.
  """
  @spec stop_client(client(), timeout()) :: :ok | {:error, :not_found}
  def stop_client(client, timeout \\ 15_000) do
    with {:ok, pid} <- resolve(client) do
      try do
        GenServer.call(pid, {:stop, timeout}, timeout + 5_000)
      catch
        :exit, _ -> :ok
      end
    end
  end

  @doc """
  Sends a request and waits for the response.

  `request` is a map with an `"@type"` key (atom keys are accepted). The default timeout
  is #{@default_timeout} ms. Use long timeouts (minutes) for history requests: TDLib
  waits out FLOOD_WAITs shorter than about a minute before answering.
  """
  @spec call(client(), map(), timeout()) :: result()
  def call(client, request, timeout \\ @default_timeout) when is_map(request) do
    with {:ok, method, body} <- Codec.prepare(request),
         {:ok, pid} <- resolve(client) do
      try do
        GenServer.call(pid, {:call, method, body, timeout}, timeout + 5_000)
      catch
        :exit, {:timeout, _} -> {:error, :timeout}
        :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> {:error, :closed}
        :exit, {{:shutdown, _}, _} -> {:error, :closed}
      end
    end
  end

  @doc "Sends a request without waiting for a response (any response is dropped)."
  @spec send(client(), map()) :: :ok | {:error, :not_found | {:invalid_request, term()}}
  def send(client, request) when is_map(request) do
    with {:ok, _method, body} <- Codec.prepare(request),
         {:ok, pid} <- resolve(client),
         do: GenServer.cast(pid, {:send, body})
  end

  @doc """
  Executes a request synchronously without a client (`td_execute`). Only some methods
  support it, e.g. `getTextEntities`, `parseTextEntities`, `getOption` for `"version"`.
  """
  @spec execute(map()) :: {:ok, map() | nil} | {:error, term()}
  def execute(request) when is_map(request), do: PortServer.execute(request)

  @doc "Subscribes the calling process to the client's events."
  @spec subscribe(client()) :: :ok | {:error, :not_found}
  def subscribe(client) do
    with {:ok, pid} <- resolve(client), do: GenServer.call(pid, {:subscribe, self()})
  end

  @doc "Unsubscribes the calling process."
  @spec unsubscribe(client()) :: :ok | {:error, :not_found}
  def unsubscribe(client) do
    with {:ok, pid} <- resolve(client), do: GenServer.call(pid, {:unsubscribe, self()})
  end

  @doc "Returns the current authorization state as `{atom, object}` (`{nil, nil}` before the first one)."
  @spec auth_state(client()) :: {ExTDLib.Auth.state() | nil, map() | nil} | {:error, :not_found}
  def auth_state(client) do
    with {:ok, pid} <- resolve(client), do: GenServer.call(pid, :auth_state)
  end

  @doc "Waits until the client is authorized (`authorizationStateReady`)."
  @spec await_ready(client(), timeout()) :: :ok | {:error, :timeout | :closed | :not_found}
  def await_ready(client, timeout \\ @default_timeout) do
    with {:ok, pid} <- resolve(client) do
      try do
        GenServer.call(pid, :await_ready, timeout)
      catch
        :exit, {:timeout, _} -> {:error, :timeout}
        :exit, _ -> {:error, :closed}
      end
    end
  end

  @doc "Returns the pid of a client by name."
  @spec whereis(term()) :: pid() | nil
  def whereis(name) do
    case Registry.lookup(ExTDLib.Registry, name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "Names of all running clients."
  @spec clients() :: [term()]
  def clients, do: Registry.select(ExTDLib.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])

  @doc """
  Books `cost` units in a per-client sliding window (`{limit, window_ms}`) identified by
  `key` and returns how many milliseconds the caller must wait before using them. If the
  wait would exceed `max_wait`, nothing is booked. Used by `ExTDLib.Messages` to pace reads.
  """
  @spec reserve(client(), term(), pos_integer(), {pos_integer(), pos_integer()}, non_neg_integer()) ::
          non_neg_integer()
  def reserve(client, key, cost, rate, max_wait \\ :infinity) do
    {:ok, pid} = resolve(client)
    GenServer.call(pid, {:reserve, key, cost, rate, max_wait})
  end

  @doc "Version of TDLib this library is built for."
  @spec tdlib_version() :: String.t()
  defdelegate tdlib_version, to: ExTDLib.Schema

  defp resolve(pid) when is_pid(pid), do: {:ok, pid}

  defp resolve(name) do
    case whereis(name) do
      nil -> {:error, :not_found}
      pid -> {:ok, pid}
    end
  end
end
