defmodule ExTDLib.ClientTest do
  # The port process is shared by all clients of the node, and one test kills it.
  use ExUnit.Case, async: false

  alias ExTDLib.{Auth, Error, Messages}

  defp start(name, extra \\ []) do
    opts =
      [
        name: name,
        api_id: 1,
        api_hash: "hash",
        database_directory: "/tmp/ex_tdlib_test/#{inspect(name)}",
        database_encryption_key: :crypto.strong_rand_bytes(32),
        use_test_dc: true,
        subscribers: [self()]
      ]
      |> Keyword.merge(extra)

    {:ok, pid} = ExTDLib.start_client(opts)
    on_exit(fn -> ExTDLib.stop_client(name) end)
    pid
  end

  defp unique, do: {:test, System.unique_integer([:positive])}

  test "interactive login: phone, code, password" do
    name = unique()
    start(name)

    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_tdlib_parameters, _}}, 5_000
    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_phone_number, _}}

    assert {:ok, %{"@type" => "ok"}} = Auth.set_phone(name, "+99966")
    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_code, %{"code_info" => _}}}

    assert {:error, %Error{code: 400, message: "PHONE_CODE_INVALID"}} = Auth.submit_code(name, "00000")
    assert {:ok, _} = Auth.submit_code(name, "12345")
    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_password, %{"password_hint" => "hint"}}}

    assert {:ok, _} = Auth.submit_password(name, "secret")
    assert :ok = ExTDLib.await_ready(name, 5_000)
    assert {:ready, %{"@type" => "authorizationStateReady"}} = ExTDLib.auth_state(name)
    assert {:ok, %{"@type" => "user"}} = ExTDLib.call(name, %{"@type" => "getMe"})
  end

  test "QR login reports the link" do
    name = unique()
    start(name)
    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_phone_number, _}}, 5_000
    assert {:ok, _} = Auth.request_qr(name)
    assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_other_device_confirmation, %{"link" => "tg://login?" <> _}}}
  end

  test "bot token logs in automatically" do
    name = unique()
    start(name, bot_token: "123:abc")
    assert :ok = ExTDLib.await_ready(name, 5_000)
  end

  test "secrets are redacted from the process status" do
    name = unique()
    pid = start(name, bot_token: "123:very-secret")
    status = :sys.get_status(pid) |> inspect(limit: :infinity)
    refute status =~ "very-secret"
    refute status =~ ~s("hash")
  end

  test "the last message and the authorization object are redacted from the process status" do
    redact = &ExTDLib.Client.format_status/1
    from = {self(), make_ref()}

    status =
      redact.(%{
        state: %ExTDLib.Client{
          auth_object: %{
            "@type" => "authorizationStateWaitOtherDeviceConfirmation",
            "link" => "tg://login?token=secret-qr"
          }
        },
        message: {:"$gen_call", from, {:call, "checkAuthenticationPassword", ~s({"password":"secret-pw"}), 5_000}}
      })

    text = inspect(status, limit: :infinity)
    refute text =~ "secret-qr"
    refute text =~ "secret-pw"
    assert text =~ "checkAuthenticationPassword"
    assert text =~ "authorizationStateWaitOtherDeviceConfirmation"

    for message <- [
          {:"$gen_cast", {:send, ~s({"text":"secret-text"})}},
          {:ex_tdlib_port, 1, ~s({"text":"secret-text"})}
        ] do
      refute inspect(redact.(%{message: message})) =~ "secret-text"
    end
  end

  test "the sys log of a client is redacted" do
    status =
      ExTDLib.Client.format_status(%{
        log: [{:in, {:ex_tdlib_port, 1, ~s({"text":"secret-text"})}}, {:in, {:"$gen_cast", {:send, "secret-text"}}}]
      })

    refute inspect(status, limit: :infinity) =~ "secret-text"
  end

  test "TDLib output, execute requests and the sys log are redacted from the port server status" do
    redact = &ExTDLib.PortServer.format_status/1
    port = :erlang.list_to_port(~c"#Port<0.1>")
    from = {self(), make_ref()}

    for message <- [
          {port, {:data, <<0, 7::32, ~s({"text":"secret-text"})::binary>>}},
          {port, {:data, <<3, 9::32, ~s({"text":"secret-text"})::binary>>}},
          {:"$gen_call", from, {:execute, ~s({"@type":"parseTextEntities","text":"secret-text"})}}
        ] do
      text = inspect(redact.(%{message: message, log: [{:in, message}]}), limit: :infinity)
      refute text =~ "secret-text"
    end

    assert {_, {:data, {0, 7, "**redacted**"}}} =
             ExTDLib.PortServer.redact_message({port, {:data, <<0, 7::32, "{}">>}})
  end

  test "atom keys, int64 normalization, unknown updates" do
    name = unique()
    start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)

    assert {:ok, %{"order" => 9_223_372_036_854_775_807}} = ExTDLib.call(name, %{"@type": :testInt64})
    assert {:ok, _} = ExTDLib.call(name, %{"@type" => "testUnknownUpdate"})
    assert_receive {:ex_tdlib, ^name, {:update, %{"@type" => "updateFromTheFuture", "payload" => %{"x" => 1}}}}
  end

  test "concurrent calls are correlated and time out independently" do
    name = unique()
    start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)

    slow = Task.async(fn -> ExTDLib.call(name, %{"@type" => "testSleep", "ms" => 300}, 100) end)
    fast = Task.async(fn -> ExTDLib.call(name, %{"@type" => "testSleep", "ms" => 10}, 1_000) end)

    assert {:error, :timeout} = Task.await(slow)
    assert {:ok, %{"@type" => "ok"}} = Task.await(fast)

    results =
      1..50
      |> Task.async_stream(fn i -> ExTDLib.call(name, %{"@type" => "testSleep", "ms" => rem(i * 7, 30)}) end)
      |> Enum.map(fn {:ok, r} -> r end)

    assert Enum.all?(results, &match?({:ok, %{"@type" => "ok"}}, &1))
  end

  test "errors carry retry_after for flood waits" do
    name = unique()
    start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)

    assert {:error, %Error{code: 429, retry_after: 31}} =
             ExTDLib.call(name, %{"@type" => "getMessages", "chat_id" => -429, "message_ids" => [1]})

    assert {:error, %Error{code: 400}} = ExTDLib.call(name, %{"@type" => "noSuchMethod"})
  end

  test "batched read by ids keeps order, chunks and reports partial results" do
    name = unique()
    start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)

    ids = Enum.map(1..250, &Messages.from_server_id/1)
    assert {:ok, messages} = Messages.get_by_ids(name, -100, ids, rate: false)
    assert Enum.map(messages, & &1["id"]) == ids

    assert {:ok, [nil, %{"id" => 5}]} = Messages.get_by_ids(name, -100, [0, 5], rate: false)

    assert {:error, %Error{retry_after: 31}, %{messages: [], next_ids: [1, 2]}} =
             Messages.get_by_ids(name, -429, [1, 2], rate: false)
  end

  test "the pacer refuses to wait longer than max_wait" do
    ids = Enum.to_list(1..30)

    other = unique()
    start(other, bot_token: "t")
    :ok = ExTDLib.await_ready(other, 5_000)

    assert {:error, %Error{code: 429, retry_after: 60}, %{messages: read, next_ids: next}} =
             Messages.get_by_ids(other, -100, ids, rate: {20, 60_000}, chunk_size: 10, max_wait: 0)

    assert length(read) == 20
    assert next == Enum.to_list(21..30)
  end

  test "stop_client closes the TDLib client and ends the process" do
    name = unique()
    pid = start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)
    ref = Process.monitor(pid)

    assert :ok = ExTDLib.stop_client(name)
    assert_receive {:ex_tdlib, ^name, {:auth_state, :closed, _}}
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    # Registry drops the name asynchronously after the process exits.
    Process.sleep(50)
    assert ExTDLib.whereis(name) == nil
  end

  test "log out closes the client and it is not restarted" do
    name = unique()
    pid = start(name, bot_token: "t")
    :ok = ExTDLib.await_ready(name, 5_000)
    ref = Process.monitor(pid)

    assert {:ok, _} = Auth.log_out(name)
    assert_receive {:ex_tdlib, ^name, {:auth_state, :logging_out, _}}
    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :closed}}
    Process.sleep(50)
    assert ExTDLib.whereis(name) == nil
  end

  test "clients survive a port crash and restore their session" do
    authorized = unique()
    start(authorized, database_directory: "/tmp/ex_tdlib_test/authorized")
    :ok = ExTDLib.await_ready(authorized, 5_000)
    client_pid = ExTDLib.whereis(authorized)
    old_os_pid = ExTDLib.PortServer.os_pid()

    slow = Task.async(fn -> ExTDLib.call(authorized, %{"@type" => "testSleep", "ms" => 5_000}) end)
    Process.sleep(50)
    :ok = ExTDLib.send(authorized, %{"@type" => "testCrash"})
    assert {:error, :port_down} = Task.await(slow)

    assert_receive {:ex_tdlib, ^authorized, {:port, :down}}, 2_000
    assert_receive {:ex_tdlib, ^authorized, {:port, :up}}, 5_000
    assert_receive {:ex_tdlib, ^authorized, {:auth_state, :ready, _}}, 5_000

    assert ExTDLib.whereis(authorized) == client_pid
    assert ExTDLib.PortServer.os_pid() != old_os_pid
    assert {:ok, %{"@type" => "user"}} = ExTDLib.call(authorized, %{"@type" => "getMe"})
  end

  test "execute runs without a client" do
    assert {:ok, %{"value" => "1.8.71"}} = ExTDLib.execute(%{"@type" => "getOption", "name" => "version"})
  end

  test "unknown clients" do
    assert {:error, :not_found} = ExTDLib.call(:nobody, %{"@type" => "getMe"})
    assert {:error, :not_found} = ExTDLib.subscribe(:nobody)
  end

  test "handler module receives updates and auth states" do
    defmodule TestHandler do
      use ExTDLib.Handler

      @impl true
      def handle_auth_state(state, _object, test_pid) do
        send(test_pid, {:handler_auth, state})
        {:ok, test_pid}
      end

      @impl true
      def handle_update(%{"@type" => type}, test_pid) do
        send(test_pid, {:handler_update, type})
        {:ok, test_pid}
      end
    end

    name = unique()
    start(name, bot_token: "t", handler: {TestHandler, self()}, subscribers: [])
    assert_receive {:handler_auth, :ready}, 5_000
    {:ok, _} = ExTDLib.call(name, %{"@type" => "testUnknownUpdate"})
    assert_receive {:handler_update, "updateFromTheFuture"}
  end
end
