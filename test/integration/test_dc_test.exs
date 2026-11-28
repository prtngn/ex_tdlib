defmodule ExTDLib.Integration.TestDCTest do
  @moduledoc """
  Runs against the real tdlib_port and Telegram's test DC.

      EX_TDLIB_INTEGRATION=1 mix test

  Credentials: TG_TEST_API_ID / TG_TEST_API_HASH if set, otherwise the public test
  credentials used by TDLib's own test suite (td/test/tdclient.cpp), which work only with
  `use_test_dc: true`. Login goes up to the code step, which is all that can be done
  without a real phone.
  """
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag timeout: 180_000

  alias ExTDLib.Auth

  # Public test credentials from td/test/tdclient.cpp (test DC only).
  @public_api_id 94_575
  @public_api_hash "a3406de8d171bb422bb6ddf3bbd800e2"

  setup do
    dir = Path.join(System.tmp_dir!(), "ex_tdlib_it_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp api do
    case {System.get_env("TG_TEST_API_ID"), System.get_env("TG_TEST_API_HASH")} do
      {id, hash} when is_binary(id) and id != "" and is_binary(hash) and hash != "" ->
        {String.to_integer(id), hash}

      _ ->
        {@public_api_id, @public_api_hash}
    end
  end

  defp start(name, dir, key, extra \\ []) do
    {api_id, api_hash} = api()

    opts =
      Keyword.merge(
        [
          name: name,
          api_id: api_id,
          api_hash: api_hash,
          use_test_dc: true,
          database_directory: dir,
          database_encryption_key: key,
          device_model: "ex_tdlib CI",
          subscribers: [self()]
        ],
        extra
      )

    {:ok, pid} = ExTDLib.start_client(opts)
    pid
  end

  test "td_execute reports the pinned TDLib version" do
    assert {:ok, %{"@type" => "optionValueString", "value" => "1.8.71"}} =
             ExTDLib.execute(%{"@type" => "getOption", "name" => "version"})
  end

  test "phone login on the test DC reaches the code step", %{dir: dir} do
    key = :crypto.strong_rand_bytes(32)
    start(:it_phone, dir, key)

    assert_receive {:ex_tdlib, :it_phone, {:auth_state, :wait_phone_number, _}}, 30_000

    # Test DC numbers: 99966XYYYY, X = DC id (1..3), YYYY random.
    phone = "99966" <> "2" <> (:rand.uniform(9999) |> Integer.to_string() |> String.pad_leading(4, "0"))

    case Auth.set_phone(:it_phone, phone) do
      {:ok, _} ->
        assert_receive {:ex_tdlib, :it_phone, {:auth_state, :wait_code, %{"code_info" => info}}}, 60_000
        assert info["phone_number"] =~ "99966"

      {:error, %ExTDLib.Error{retry_after: seconds}} when is_integer(seconds) ->
        # The test DC throttles frequent logins from one IP; the request did reach Telegram.
        IO.puts("test DC flood wait #{seconds}s, code step not reached")
    end

    assert {:ok, %{"@type" => "updates"}} = ExTDLib.call(:it_phone, %{"@type" => "getCurrentState"})
    assert :ok = ExTDLib.stop_client(:it_phone)
  end

  test "the database is encrypted: a wrong key is rejected", %{dir: dir} do
    key = :crypto.strong_rand_bytes(32)
    start(:it_key, dir, key)
    assert_receive {:ex_tdlib, :it_key, {:auth_state, :wait_phone_number, _}}, 30_000
    assert :ok = ExTDLib.stop_client(:it_key)

    # Same key: the database opens.
    start(:it_key, dir, key)
    assert_receive {:ex_tdlib, :it_key, {:auth_state, :wait_phone_number, _}}, 30_000
    assert :ok = ExTDLib.stop_client(:it_key)

    # Another key: setTdlibParameters fails.
    start(:it_key, dir, :crypto.strong_rand_bytes(32))
    assert_receive {:ex_tdlib, :it_key, {:error, "setTdlibParameters", %ExTDLib.Error{message: message}}}, 30_000
    assert message =~ ~r/encryption key/i
    ExTDLib.stop_client(:it_key)
  end

  test "many clients share one port process", %{dir: dir} do
    names = for i <- 1..20, do: {:it_multi, i}

    rss_before = rss()

    Enum.each(names, fn name ->
      start(name, Path.join(dir, inspect(name)), :crypto.strong_rand_bytes(32))
    end)

    for name <- names do
      assert_receive {:ex_tdlib, ^name, {:auth_state, :wait_phone_number, _}}, 60_000
    end

    rss_after = rss()
    IO.puts("tdlib_port RSS: #{rss_before} kB before, #{rss_after} kB with #{length(names)} more clients")

    results =
      names
      |> Task.async_stream(fn name -> ExTDLib.call(name, %{"@type" => "getOption", "name" => "version"}) end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, %{"value" => "1.8.71"}}, &1))
    Enum.each(names, &ExTDLib.stop_client/1)
  end

  defp rss do
    case ExTDLib.PortServer.os_pid() do
      nil ->
        0

      os_pid ->
        "/proc/#{os_pid}/status"
        |> File.read!()
        |> then(&Regex.run(~r/VmRSS:\s+(\d+)/, &1))
        |> then(fn [_, kb] -> String.to_integer(kb) end)
    end
  end
end
