# Memory and throughput of the real tdlib_port.
#
#   EX_TDLIB_PORT_PATH=/path/to/tdlib_port mix run bench/multiplex.exs [clients...]
#
# Starts clients on the test DC (no login), measures RSS of the port process and the
# round-trip rate of a local request (getOption "version") through ExTDLib.call/3.

counts = case System.argv() do
  [] -> [1, 10, 50]
  args -> Enum.map(args, &String.to_integer/1)
end

base = Path.join(System.tmp_dir!(), "ex_tdlib_bench_#{System.os_time()}")

rss = fn ->
  pid = ExTDLib.PortServer.os_pid()
  [_, kb] = Regex.run(~r/VmRSS:\s+(\d+)/, File.read!("/proc/#{pid}/status"))
  threads = Regex.run(~r/Threads:\s+(\d+)/, File.read!("/proc/#{pid}/status")) |> List.last()
  {div(String.to_integer(kb), 1024), threads}
end

start = fn i ->
  {:ok, _} =
    ExTDLib.start_client(
      name: {:bench, i},
      api_id: 94_575,
      api_hash: "a3406de8d171bb422bb6ddf3bbd800e2",
      use_test_dc: true,
      database_directory: Path.join(base, "#{i}"),
      database_encryption_key: :crypto.strong_rand_bytes(32),
      subscribers: [self()]
    )
end

started =
  Enum.reduce(counts, 0, fn n, started ->
    Enum.each((started + 1)..n//1, start)

    for i <- (started + 1)..n//1 do
      receive do
        {:ex_tdlib, {:bench, ^i}, {:auth_state, :wait_phone_number, _}} -> :ok
      after
        60_000 -> raise "client #{i} did not reach wait_phone_number"
      end
    end

    Process.sleep(2_000)
    {mb, threads} = rss.()
    IO.puts("clients=#{n} rss=#{mb}MB threads=#{threads}")
    n
  end)

calls = 20_000
request = %{"@type" => "getOption", "name" => "version"}

{us, _} =
  :timer.tc(fn ->
    1..calls
    |> Task.async_stream(fn i -> {:ok, _} = ExTDLib.call({:bench, rem(i, started) + 1}, request) end,
      max_concurrency: 64
    )
    |> Stream.run()
  end)

IO.puts("#{calls} calls over #{started} clients: #{round(calls / (us / 1_000_000))} calls/s, #{Float.round(us / calls, 1)} us/call amortized")

{us1, _} = :timer.tc(fn -> for _ <- 1..2_000, do: {:ok, _} = ExTDLib.call({:bench, 1}, request) end)
IO.puts("sequential round trip: #{Float.round(us1 / 2_000, 1)} us")

Enum.each(1..started, &ExTDLib.stop_client({:bench, &1}))
File.rm_rf!(base)
