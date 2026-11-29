defmodule ExTDLib.PortServer do
  @moduledoc """
  Owns the `tdlib_port` OS process and routes TDLib output to client processes.

  One OS process serves all clients of the node: TDLib shares its thread pool and
  network layer between clients created with `td_create_client_id`, so an idle client
  costs a few megabytes instead of a whole process.

  The port is opened lazily, on the first `create_client/1` or `execute/1`. If the OS
  process exits, this server stops and is restarted by the supervisor; every
  `ExTDLib.Client` monitors it, fails its pending calls with `{:error, :port_down}`,
  creates a new TDLib client in the new process and sends its parameters again. TDLib
  restores an authorized session from its database, so no user interaction is needed.

  Requests go straight from client processes to the port (`send_request/3`); only
  client creation, `execute/1` and output routing pass through this process.
  """

  use GenServer
  require Logger

  @protocol_version 1

  @type client_id :: pos_integer()

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, shutdown: close_timeout_ms() + 2_000}
  end

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Creates a TDLib client whose output is sent to `owner` as
  `{:ex_tdlib_port, client_id, json}` messages.
  """
  @spec create_client(pid(), GenServer.server()) ::
          {:ok, client_id(), port(), pid()} | {:error, term()}
  def create_client(owner, server \\ __MODULE__) do
    GenServer.call(server, {:create_client, owner}, 15_000)
  catch
    :exit, reason -> {:error, {:port_server_unavailable, reason}}
  end

  @doc "Sends a JSON request to a client. May be called from any process."
  @spec send_request(port(), client_id(), iodata()) :: :ok | {:error, :port_down}
  def send_request(port, client_id, json) do
    Port.command(port, [<<2, client_id::32>> | json])
    :ok
  rescue
    ArgumentError -> {:error, :port_down}
  end

  @doc """
  Synchronously executes a request that TDLib allows to run without a client
  (`td_execute`), e.g. `getTextEntities` or `setLogVerbosityLevel`.
  """
  @spec execute(map(), GenServer.server()) :: {:ok, map() | nil} | {:error, term()}
  def execute(request, server \\ __MODULE__) do
    GenServer.call(server, {:execute, ExTDLib.Codec.encode!(request)}, 15_000)
  catch
    :exit, reason -> {:error, {:port_server_unavailable, reason}}
  end

  @doc "Tells the server that a client was closed cleanly and needs no further routing."
  @spec detach(pid(), client_id()) :: :ok
  def detach(server, client_id), do: GenServer.cast(server, {:detach, client_id})

  @doc "OS pid of the port program, if it is running."
  @spec os_pid(GenServer.server()) :: non_neg_integer() | nil
  def os_pid(server \\ __MODULE__), do: GenServer.call(server, :os_pid)

  ## Callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       port: nil,
       path: Keyword.get(opts, :path),
       next_ref: 1,
       pending: %{},
       clients: %{},
       monitors: %{}
     }}
  end

  @impl true
  def handle_call(:os_pid, _from, %{port: nil} = state), do: {:reply, nil, state}

  def handle_call(:os_pid, _from, state) do
    {:reply, state.port |> Port.info(:os_pid) |> elem(1), state}
  end

  def handle_call(request, from, %{port: nil} = state) do
    case open_port(state) do
      {:ok, state} -> handle_call(request, from, state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:create_client, owner}, from, state) do
    {ref, state} = next_ref(state)
    Port.command(state.port, <<1, ref::32>>)
    {:noreply, put_in(state.pending[ref], {:create, from, owner})}
  end

  def handle_call({:execute, json}, from, state) do
    {ref, state} = next_ref(state)
    Port.command(state.port, [<<3, ref::32>> | json])
    {:noreply, put_in(state.pending[ref], {:execute, from})}
  end

  @impl true
  def handle_cast({:detach, client_id}, state) do
    {:noreply, forget_client(state, client_id)}
  end

  @impl true
  def handle_info({port, {:data, <<0, client_id::32, json::binary>>}}, %{port: port} = state) do
    case state.clients do
      %{^client_id => {pid, _mref}} -> send(pid, {:ex_tdlib_port, client_id, json})
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info({port, {:data, <<1, ref::32, client_id::32>>}}, %{port: port} = state) do
    case Map.pop(state.pending, ref) do
      {{:create, from, owner}, pending} ->
        mref = Process.monitor(owner)

        state = %{
          state
          | pending: pending,
            clients: Map.put(state.clients, client_id, {owner, mref}),
            monitors: Map.put(state.monitors, mref, client_id)
        }

        GenServer.reply(from, {:ok, client_id, port, self()})
        {:noreply, state}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:data, <<3, ref::32, json::binary>>}}, %{port: port} = state) do
    case Map.pop(state.pending, ref) do
      {{:execute, from}, pending} ->
        reply =
          case json do
            "" -> {:ok, nil}
            json -> ExTDLib.Codec.decode(json)
          end

        GenServer.reply(from, reply)
        {:noreply, %{state | pending: pending}}

      {nil, _} ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:data, <<2, version::32>>}}, %{port: port} = state) do
    if version != @protocol_version do
      Logger.warning("ex_tdlib: tdlib_port speaks protocol #{version}, expected #{@protocol_version}")
    end

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.error("ex_tdlib: tdlib_port exited with status #{status}")
    :telemetry.execute([:ex_tdlib, :port, :exit], %{status: status}, %{clients: map_size(state.clients)})
    fail_pending(state, :port_down)
    {:stop, {:shutdown, {:port_exited, status}}, %{state | port: nil, pending: %{}}}
  end

  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mref) do
      {nil, _} ->
        {:noreply, state}

      {client_id, monitors} ->
        # The owner died without closing its TDLib client: close it to free resources.
        if state.port, do: send_request(state.port, client_id, ~s({"@type":"close"}))
        {:noreply, %{state | monitors: monitors, clients: Map.delete(state.clients, client_id)}}
    end
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state), do: {:noreply, state}
  def handle_info({:EXIT, _other, reason}, state), do: {:stop, reason, state}
  def handle_info(_msg, state), do: {:noreply, state}

  # TDLib output (`<<0, client_id, json>>`: updates of every account), `execute` answers
  # and `execute` requests (e.g. `parseTextEntities` with the text being sent) never go
  # into a crash report or a `:sys` log; the tag and the client id or ref are kept.
  @impl true
  def format_status(status) do
    status
    |> Map.update(:message, nil, &redact_message/1)
    |> Map.update(:log, [], fn log -> Enum.map(log, &redact_log_entry/1) end)
  end

  @doc false
  def redact_message({port, {:data, <<tag, id::32, _rest::binary>>}}) when tag in [0, 3],
    do: {port, {:data, {tag, id, "**redacted**"}}}

  def redact_message({:"$gen_call", from, {:execute, _json}}), do: {:"$gen_call", from, {:execute, "**redacted**"}}
  def redact_message({:execute, _json}), do: {:execute, "**redacted**"}
  def redact_message(message), do: message

  defp redact_log_entry(entry) when is_tuple(entry) do
    entry |> Tuple.to_list() |> Enum.map(&redact_message/1) |> List.to_tuple()
  end

  defp redact_log_entry(entry), do: entry

  @impl true
  def terminate(_reason, %{port: port}) when is_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        nil -> nil
      end

    # Closing stdin makes tdlib_port close its remaining clients and exit. Wait for it:
    # a new port must not open the same databases while the old one still holds their locks.
    Port.close(port)
    if os_pid, do: wait_os_exit(os_pid, System.monotonic_time(:millisecond) + close_timeout_ms() + 1_000)
    :ok
  catch
    _, _ -> :ok
  end

  def terminate(_reason, _state), do: :ok

  ## Internals

  defp open_port(state) do
    path = state.path || ExTDLib.Native.port_path()

    if File.regular?(path) do
      args = [
        "--verbosity",
        to_string(Application.get_env(:ex_tdlib, :tdlib_verbosity, 1)),
        "--close-timeout",
        to_string(div(close_timeout_ms(), 1000))
      ]

      port =
        Port.open({:spawn_executable, path}, [
          :binary,
          {:packet, 4},
          :exit_status,
          :use_stdio,
          args: args
        ])

      {:os_pid, os_pid} = Port.info(port, :os_pid)
      :telemetry.execute([:ex_tdlib, :port, :start], %{system_time: System.system_time()}, %{os_pid: os_pid})
      {:ok, %{state | port: port}}
    else
      Logger.error("ex_tdlib: tdlib_port not found at #{path}; run `mix ex_tdlib.install` or set :port_path")
      {:error, {:port_not_found, path}}
    end
  end

  defp close_timeout_ms, do: Application.get_env(:ex_tdlib, :close_timeout_seconds, 10) * 1000

  defp wait_os_exit(os_pid, deadline) do
    cond do
      not File.exists?("/proc/#{os_pid}") ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        :timeout

      true ->
        Process.sleep(20)
        wait_os_exit(os_pid, deadline)
    end
  end

  defp next_ref(state), do: {state.next_ref, %{state | next_ref: rem(state.next_ref, 0xFFFFFFFF) + 1}}

  defp forget_client(state, client_id) do
    case Map.pop(state.clients, client_id) do
      {{_pid, mref}, clients} ->
        Process.demonitor(mref, [:flush])
        %{state | clients: clients, monitors: Map.delete(state.monitors, mref)}

      {nil, _} ->
        state
    end
  end

  defp fail_pending(state, reason) do
    Enum.each(state.pending, fn
      {_ref, {:create, from, _owner}} -> GenServer.reply(from, {:error, reason})
      {_ref, {:execute, from}} -> GenServer.reply(from, {:error, reason})
    end)
  end
end
