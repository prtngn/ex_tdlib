defmodule ExTDLib.Client do
  @moduledoc """
  A process that owns one TDLib client (one Telegram account).

  Clients are started under `ExTDLib.ClientSupervisor` with `ExTDLib.start_client/1` and
  registered in `ExTDLib.Registry` under their `:name`. See `ExTDLib` for the options and
  the public API; this module holds the process implementation.

  Responsibilities:

    * create the TDLib client in the shared `ExTDLib.PortServer` and re-create it when
      the port process restarts (parameters are sent again, the session is restored from
      the TDLib database);
    * answer `authorizationStateWaitTdlibParameters` (always with a database encryption
      key) and, for bots, `authorizationStateWaitPhoneNumber` with the bot token;
    * correlate requests and responses through `@extra`, with a timeout per call;
    * decode output and deliver updates and authorization states to the handler module
      and to subscribed processes.
  """

  use GenServer, restart: :transient
  require Logger

  alias ExTDLib.{Auth, Codec, Error, PortServer}

  @max_backoff 5_000
  @close_wait 5_000

  defstruct [
    :name,
    :client_id,
    :port,
    :port_server,
    :port_server_pid,
    :port_monitor,
    :parameters,
    :bot_token,
    :handler,
    :stopping,
    int64: :integer,
    auth_state: nil,
    auth_object: nil,
    subscribers: %{},
    pending: %{},
    waiters: [],
    next_extra: 1,
    backoff: 200,
    attached_once?: false,
    rate_windows: %{},
    parameter_retries: 0
  ]

  @doc false
  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :name)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      shutdown: @close_wait + 1_000
    }
  end

  @doc false
  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: via(name))
  end

  @doc false
  def via(name), do: {:via, Registry, {ExTDLib.Registry, name}}

  ## Callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, parameters} <- build_parameters(opts),
         {:ok, handler} <- init_handler(Keyword.get(opts, :handler)) do
      state = %__MODULE__{
        name: Keyword.fetch!(opts, :name),
        parameters: parameters,
        bot_token: Keyword.get(opts, :bot_token),
        handler: handler,
        int64: Keyword.get(opts, :int64, :integer),
        port_server: Keyword.get(opts, :port_server, PortServer)
      }

      state = Enum.reduce(Keyword.get(opts, :subscribers, []), state, &add_subscriber(&2, &1))
      {:ok, state, {:continue, :attach}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_continue(:attach, state), do: {:noreply, attach(state)}

  @impl true
  def handle_call({:call, method, body, timeout}, from, state) do
    {:noreply, send_prepared(state, method, body, from, timeout)}
  end

  def handle_call({:subscribe, pid}, _from, state) do
    {:reply, :ok, add_subscriber(state, pid)}
  end

  def handle_call({:unsubscribe, pid}, _from, state) do
    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, subscribers} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, %{state | subscribers: subscribers}}
    end
  end

  def handle_call(:auth_state, _from, state) do
    {:reply, {state.auth_state, state.auth_object}, state}
  end

  def handle_call(:await_ready, from, state) do
    case state.auth_state do
      :ready -> {:reply, :ok, state}
      :closed -> {:reply, {:error, :closed}, state}
      _ -> {:noreply, %{state | waiters: [from | state.waiters]}}
    end
  end

  def handle_call(:client_id, _from, state), do: {:reply, state.client_id, state}

  def handle_call({:reserve, key, cost, {limit, window_ms}, max_wait}, _from, state) do
    now = System.monotonic_time(:millisecond)
    entries = Map.get(state.rate_windows, key, [])
    {wait, booked} = ExTDLib.RateLimit.reserve(entries, now, cost, limit, window_ms)

    if wait <= max_wait do
      {:reply, wait, %{state | rate_windows: Map.put(state.rate_windows, key, booked)}}
    else
      {:reply, wait, state}
    end
  end

  def handle_call({:stop, timeout}, from, state) do
    if state.client_id do
      send_raw(state, %{"@type" => "close"})
      Process.send_after(self(), :stop_timeout, timeout)
      {:noreply, %{state | stopping: from}}
    else
      {:stop, :normal, :ok, state}
    end
  end

  @impl true
  def handle_cast({:send, body}, state) do
    if state.client_id, do: PortServer.send_request(state.port, state.client_id, Codec.without_extra(body))
    {:noreply, state}
  end

  @impl true
  def handle_info({:ex_tdlib_port, client_id, json}, %{client_id: client_id} = state) do
    case Codec.decode(json, state.int64) do
      {:ok, object} ->
        handle_object(object, state)

      {:error, error} ->
        # The error holds the whole JSON (message text): log its position and size only.
        Logger.warning(
          "ex_tdlib #{inspect(state.name)}: cannot decode TDLib output " <>
            "(#{byte_size(json)} bytes, #{decode_error_position(error)})"
        )

        {:noreply, state}
    end
  end

  # Output of a TDLib client from an earlier port process.
  def handle_info({:ex_tdlib_port, _other, _json}, state), do: {:noreply, state}

  def handle_info({:call_timeout, extra}, state) do
    case Map.pop(state.pending, extra) do
      {nil, _} ->
        {:noreply, state}

      {{from, _timer, method, started}, pending} ->
        emit_request(state, method, started, :timeout)
        reply_to(from, {:error, :timeout})
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{port_monitor: ref} = state) do
    Logger.warning("ex_tdlib #{inspect(state.name)}: port process went down, re-attaching")
    state = fail_pending(state, :port_down)
    state = %{state | client_id: nil, port: nil, port_monitor: nil, port_server_pid: nil}
    state = notify(state, {:port, :down})

    if state.stopping do
      GenServer.reply(state.stopping, :ok)
      {:stop, :normal, state}
    else
      {:noreply, schedule_attach(state)}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case state.subscribers do
      %{^pid => ^ref} -> {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}
      _ -> {:noreply, state}
    end
  end

  def handle_info(:attach, state), do: {:noreply, attach(state)}

  def handle_info(:retry_parameters, %{auth_state: :wait_tdlib_parameters} = state) do
    {:noreply, auto_auth(:wait_tdlib_parameters, state)}
  end

  def handle_info(:retry_parameters, state), do: {:noreply, state}

  def handle_info(:stop_timeout, %{stopping: from} = state) when from != nil do
    GenServer.reply(from, :ok)
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.client_id && state.auth_state != :closed do
      send_raw(state, %{"@type" => "close"})
      wait_closed(state, System.monotonic_time(:millisecond) + @close_wait)
    end

    if state.port_server_pid && state.client_id,
      do: PortServer.detach(state.port_server_pid, state.client_id)

    :ok
  catch
    _, _ -> :ok
  end

  # A crash report prints the state and the last message. Neither may show a
  # secret or conversation content: the bot token, the database key, a
  # request body (a 2FA password, a message to send), TDLib's raw output (a
  # received message) or the authorization object (a QR login link).
  @impl true
  def format_status(status) do
    status
    |> Map.update(:state, nil, &redact_state/1)
    |> redact_message()
    |> Map.update(:log, [], fn log -> Enum.map(log, &redact_log_entry/1) end)
  end

  defp redact_log_entry(entry) when is_tuple(entry) do
    entry |> Tuple.to_list() |> Enum.map(&redact_last_message/1) |> List.to_tuple()
  end

  defp redact_log_entry(entry), do: entry

  defp redact_state(%__MODULE__{} = state) do
    %{
      state
      | bot_token: redact(state.bot_token),
        parameters: redact_parameters(state.parameters),
        auth_object: redact_auth_object(state.auth_object)
    }
  end

  defp redact_state(other), do: other

  defp redact_message(%{message: message} = status), do: %{status | message: redact_last_message(message)}
  defp redact_message(status), do: status

  defp redact_last_message({:"$gen_call", from, {:call, method, _body, timeout}}),
    do: {:"$gen_call", from, {:call, method, "**redacted**", timeout}}

  defp redact_last_message({:"$gen_cast", {:send, _body}}), do: {:"$gen_cast", {:send, "**redacted**"}}

  defp redact_last_message({:ex_tdlib_port, client_id, _json}), do: {:ex_tdlib_port, client_id, "**redacted**"}

  defp redact_last_message(message), do: message

  defp redact_auth_object(%{"@type" => type}), do: %{"@type" => type}
  defp redact_auth_object(other), do: redact(other)

  ## Attaching to the port

  defp attach(state) do
    case PortServer.create_client(self(), state.port_server) do
      {:ok, client_id, port, server_pid} ->
        ref = Process.monitor(server_pid)

        state = %{
          state
          | client_id: client_id,
            port: port,
            port_monitor: ref,
            port_server_pid: server_pid,
            parameter_retries: 0,
            backoff: 200,
            auth_state: nil,
            auth_object: nil
        }

        # TDLib creates the client lazily, on the first request.
        state = send_request(state, %{"@type" => "getAuthorizationState"}, {:internal, :initial}, 30_000)
        if state.attached_once?, do: notify(state, {:port, :up}), else: %{state | attached_once?: true}

      {:error, reason} ->
        Logger.warning("ex_tdlib #{inspect(state.name)}: cannot attach to port: #{inspect(reason)}")
        schedule_attach(state)
    end
  end

  defp schedule_attach(state) do
    Process.send_after(self(), :attach, state.backoff)
    %{state | backoff: min(state.backoff * 2, @max_backoff)}
  end

  ## Requests

  # Requests the client sends on its own (trusted maps).
  defp send_request(state, request, from, timeout) do
    {:ok, method, body} = Codec.prepare(request)
    send_prepared(state, method, body, from, timeout)
  end

  defp send_prepared(%{client_id: nil} = state, _method, _body, from, _timeout) do
    reply_to(from, {:error, :port_down})
    state
  end

  defp send_prepared(state, method, body, from, timeout) do
    extra = state.next_extra

    case PortServer.send_request(state.port, state.client_id, Codec.with_extra(body, extra)) do
      :ok ->
        timer = Process.send_after(self(), {:call_timeout, extra}, timeout)
        entry = {from, timer, method, System.monotonic_time()}
        %{state | pending: Map.put(state.pending, extra, entry), next_extra: extra + 1}

      {:error, reason} ->
        reply_to(from, {:error, reason})
        state
    end
  end

  defp send_raw(state, request) do
    {:ok, _method, body} = Codec.prepare(request)
    PortServer.send_request(state.port, state.client_id, Codec.without_extra(body))
  end

  ## Output

  defp handle_object(%{"@extra" => extra} = object, state) when is_integer(extra) do
    object = Map.drop(object, ["@extra", "@client_id"])

    case Map.pop(state.pending, extra) do
      {nil, _} ->
        {:noreply, state}

      {{from, timer, method, started}, pending} ->
        Process.cancel_timer(timer)
        state = %{state | pending: pending}

        result =
          case object do
            %{"@type" => "error"} -> {:error, Error.from_object(object)}
            _ -> {:ok, object}
          end

        emit_request(state, method, started, result)
        handle_response(from, method, result, state)
    end
  end

  defp handle_object(object, state) do
    object = Map.delete(object, "@client_id")
    type = Map.get(object, "@type")
    :telemetry.execute([:ex_tdlib, :update], %{count: 1}, %{client: state.name, type: type})

    state = notify(state, {:update, object})

    case object do
      %{"@type" => "updateAuthorizationState", "authorization_state" => auth} ->
        handle_auth_state(auth, state)

      _ ->
        {:noreply, call_handler(state, :handle_update, [object])}
    end
  end

  defp handle_response({:internal, tag}, method, {:error, error}, state) do
    if tag == :set_tdlib_parameters and lock_error?(error, state) do
      # The database is still locked by a previous port process that is closing: retry.
      Process.send_after(self(), :retry_parameters, 500)
      {:noreply, %{state | parameter_retries: state.parameter_retries + 1}}
    else
      Logger.warning(
        "ex_tdlib #{inspect(state.name)}: #{method} (#{inspect(tag)}) failed: #{error.code} #{error.message}"
      )

      {:noreply, notify(state, {:error, method, error})}
    end
  end

  defp handle_response({:internal, _tag}, _method, {:ok, _}, state), do: {:noreply, state}

  defp handle_response(from, _method, result, state) do
    GenServer.reply(from, result)
    {:noreply, state}
  end

  defp lock_error?(%Error{message: message}, state) do
    state.parameter_retries < 20 and state.auth_state == :wait_tdlib_parameters and message =~ ~r/lock/i
  end

  defp handle_auth_state(%{"@type" => type} = auth, state) do
    atom = Auth.state_atom(type)
    state = %{state | auth_state: atom, auth_object: auth}
    :telemetry.execute([:ex_tdlib, :auth_state], %{count: 1}, %{client: state.name, state: atom})

    state = notify(state, {:auth_state, atom, auth})
    state = call_handler(state, :handle_auth_state, [atom, auth])
    state = auto_auth(atom, state)

    case atom do
      :ready ->
        Enum.each(state.waiters, &GenServer.reply(&1, :ok))
        {:noreply, %{state | waiters: []}}

      :closed ->
        Enum.each(state.waiters, &GenServer.reply(&1, {:error, :closed}))
        state = fail_pending(%{state | waiters: []}, :closed)
        PortServer.detach(state.port_server_pid, state.client_id)

        if state.stopping do
          GenServer.reply(state.stopping, :ok)
          {:stop, :normal, %{state | stopping: nil, client_id: nil}}
        else
          {:stop, {:shutdown, :closed}, %{state | client_id: nil}}
        end

      _ ->
        {:noreply, state}
    end
  end

  defp auto_auth(:wait_tdlib_parameters, state) do
    request = Map.put(state.parameters, "@type", "setTdlibParameters")
    send_request(state, request, {:internal, :set_tdlib_parameters}, 60_000)
  end

  defp auto_auth(:wait_phone_number, %{bot_token: token} = state) when is_binary(token) do
    request = %{"@type" => "checkAuthenticationBotToken", "token" => token}
    send_request(state, request, {:internal, :bot_token}, 60_000)
  end

  defp auto_auth(_atom, state), do: state

  ## Subscribers and handler

  defp add_subscriber(state, pid) when is_pid(pid) do
    if Map.has_key?(state.subscribers, pid) do
      state
    else
      %{state | subscribers: Map.put(state.subscribers, pid, Process.monitor(pid))}
    end
  end

  defp notify(state, event) do
    message = {:ex_tdlib, state.name, event}
    Enum.each(state.subscribers, fn {pid, _ref} -> send(pid, message) end)
    state
  end

  defp init_handler(nil), do: {:ok, nil}

  defp init_handler({module, arg}) when is_atom(module) do
    case module.init(arg) do
      {:ok, handler_state} -> {:ok, {module, handler_state}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp init_handler(module) when is_atom(module), do: init_handler({module, nil})

  defp call_handler(%{handler: nil} = state, _fun, _args), do: state

  defp call_handler(%{handler: {module, handler_state}} = state, fun, args) do
    {:ok, handler_state} = apply(module, fun, args ++ [handler_state])
    %{state | handler: {module, handler_state}}
  end

  ## Helpers

  defp fail_pending(state, reason) do
    Enum.each(state.pending, fn {_extra, {from, timer, _method, _started}} ->
      Process.cancel_timer(timer)
      reply_to(from, {:error, reason})
    end)

    %{state | pending: %{}}
  end

  defp reply_to({:internal, _}, _reply), do: :ok
  defp reply_to(from, reply), do: GenServer.reply(from, reply)

  defp emit_request(state, method, started, result) do
    {status, code} =
      case result do
        {:ok, _} -> {:ok, nil}
        {:error, %Error{code: code}} -> {:error, code}
        :timeout -> {:timeout, nil}
      end

    :telemetry.execute(
      [:ex_tdlib, :request, :stop],
      %{duration: System.monotonic_time() - started},
      %{client: state.name, method: method, status: status, error_code: code}
    )
  end

  defp wait_closed(state, deadline) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)
    client_id = state.client_id

    receive do
      {:ex_tdlib_port, ^client_id, json} ->
        if String.contains?(json, "authorizationStateClosed"), do: :ok, else: wait_closed(state, deadline)
    after
      timeout -> :timeout
    end
  end

  defp decode_error_position(%{position: position}), do: "error at position #{position}"
  defp decode_error_position(_error), do: "invalid JSON"

  defp redact(nil), do: nil
  defp redact(_), do: "**redacted**"

  defp redact_parameters(nil), do: nil

  defp redact_parameters(parameters) do
    parameters
    |> Map.put("database_encryption_key", "**redacted**")
    |> Map.put("api_hash", "**redacted**")
  end

  @doc false
  def build_parameters(opts) do
    with {:ok, api_id} <- fetch(opts, :api_id, &is_integer/1, "an integer"),
         {:ok, api_hash} <- fetch(opts, :api_hash, &non_empty_binary?/1, "a non-empty string"),
         {:ok, dir} <- fetch(opts, :database_directory, &non_empty_binary?/1, "a non-empty string"),
         {:ok, key} <-
           fetch(
             opts,
             :database_encryption_key,
             &non_empty_binary?/1,
             "a non-empty binary (database encryption is mandatory)"
           ) do
      {:ok,
       %{
         "use_test_dc" => Keyword.get(opts, :use_test_dc, false),
         "database_directory" => dir,
         "files_directory" => Keyword.get(opts, :files_directory, ""),
         "database_encryption_key" => Base.encode64(key),
         "use_file_database" => Keyword.get(opts, :use_file_database, true),
         "use_chat_info_database" => Keyword.get(opts, :use_chat_info_database, true),
         "use_message_database" => Keyword.get(opts, :use_message_database, true),
         "use_secret_chats" => Keyword.get(opts, :use_secret_chats, false),
         "api_id" => api_id,
         "api_hash" => api_hash,
         "system_language_code" => Keyword.get(opts, :system_language_code, "en"),
         "device_model" => Keyword.get(opts, :device_model, "ExTDLib"),
         "system_version" => Keyword.get(opts, :system_version, ""),
         "application_version" => Keyword.get(opts, :application_version, app_version())
       }}
    end
  end

  defp fetch(opts, key, valid?, expected) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        if valid?.(value), do: {:ok, value}, else: {:error, {:invalid_option, key, "expected #{expected}"}}

      :error ->
        {:error, {:missing_option, key}}
    end
  end

  defp non_empty_binary?(value), do: is_binary(value) and byte_size(value) > 0

  defp app_version, do: to_string(Application.spec(:ex_tdlib, :vsn) || "0")
end
