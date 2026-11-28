# ExTDLib

Elixir client for [TDLib](https://github.com/tdlib/td) (Telegram Database Library) — log in
to Telegram as a user or a bot over MTProto and use the full TDLib API from Elixir.

- **One OS process for all accounts.** A small C++ port program (`tdlib_port`, statically
  linked with TDLib) multiplexes any number of TDLib clients through
  `td_create_client_id`, so they share TDLib's thread pool and network layer. A crash in
  native code cannot take the BEAM down.
- **Request/response correlation.** `ExTDLib.call/3` matches responses through `@extra`,
  with a timeout per call; errors come back as `%ExTDLib.Error{}` with `retry_after` for
  flood waits.
- **Supervised clients.** Each account is a process under the library's supervisor,
  registered by a name of your choice. If the port process dies, clients re-create their
  TDLib clients in the new one and TDLib restores the sessions from its database.
- **Authorization state machine.** Phone + code + 2FA password, QR code, registration,
  bot token; every state is delivered as an event, nothing secret is stored.
- **Runtime configuration.** Port path, `api_id`/`api_hash`, directories and the database
  encryption key (mandatory) are given at runtime, so releases work.
- **Nothing is lost.** Objects are plain maps; types unknown to this version pass through.
  `int64` fields that TDLib sends as strings are converted to integers using the schema of
  the pinned TDLib version.
- **Prebuilt binaries.** TDLib **1.8.71** + port for Linux x86_64 and aarch64 in GitHub
  Releases, downloaded with checksum verification by `mix ex_tdlib.install`.

## Installation

```elixir
def deps do
  [{:ex_tdlib, github: "prtngn/ex_tdlib"}]
end
```

Then fetch the native part (Linux, glibc 2.35+):

```sh
mix deps.get
mix ex_tdlib.install
```

The binary lands in `priv/native/tdlib_port` of the dependency and is included in
`mix release`. To keep it elsewhere (e.g. in a Docker layer), install with
`mix ex_tdlib.install --dest /opt/tdlib_port` and point the library at it at runtime:

```elixir
# config/runtime.exs
config :ex_tdlib, port_path: "/opt/tdlib_port"   # or EX_TDLIB_PORT_PATH env var
```

Other runtime settings: `:tdlib_verbosity` (TDLib log level written to stderr, default 1)
and `:close_timeout_seconds` (how long the port waits for clients to close on shutdown,
default 10).

### Building locally

```sh
# 1. TDLib (cmake, gperf, C++17 compiler, OpenSSL and zlib headers; 30-60 min)
scripts/build_tdlib.sh /opt/tdlib          # or unpack tdlib-1.8.71-<target>.tar.gz from the release
# 2. The port (cmake, C++ compiler; seconds)
mix ex_tdlib.build --tdlib-dir /opt/tdlib
```

## Usage

```elixir
{:ok, _pid} =
  ExTDLib.start_client(
    name: {:account, 42},
    api_id: 12345,                                  # https://my.telegram.org
    api_hash: System.fetch_env!("TG_API_HASH"),
    database_directory: "/data/tdlib/42",
    database_encryption_key: key,                   # e.g. :crypto.strong_rand_bytes(32), stored elsewhere
    subscribers: [self()]
  )

# Authorization events
receive do
  {:ex_tdlib, {:account, 42}, {:auth_state, :wait_phone_number, _}} ->
    ExTDLib.Auth.set_phone({:account, 42}, "+15551234567")   # or ExTDLib.Auth.request_qr/1
end

receive do
  {:ex_tdlib, {:account, 42}, {:auth_state, :wait_code, _}} ->
    ExTDLib.Auth.submit_code({:account, 42}, code_from_user)
end

# ... {:auth_state, :wait_password, %{"password_hint" => hint}} -> ExTDLib.Auth.submit_password/2

:ok = ExTDLib.await_ready({:account, 42})
{:ok, me} = ExTDLib.call({:account, 42}, %{"@type" => "getMe"})

# Updates
receive do
  {:ex_tdlib, {:account, 42}, {:update, %{"@type" => "updateNewMessage", "message" => message}}} -> message
end

ExTDLib.stop_client({:account, 42})   # closes TDLib cleanly; the session stays valid
```

Bots: pass `bot_token: "123:ABC"` and the client logs in by itself.

Instead of subscribing a process you can pass `handler: {MyHandler, arg}` with a module
implementing `ExTDLib.Handler`; it runs inside the client process.

### Events

Subscribers receive `{:ex_tdlib, name, event}`:

| Event | Meaning |
|-------|---------|
| `{:update, map}` | any update, including unknown types |
| `{:auth_state, atom, map}` | authorization state, see `ExTDLib.Auth` |
| `{:error, method, %ExTDLib.Error{}}` | a request the library sent itself failed (e.g. wrong encryption key) |
| `{:port, :down}` / `{:port, :up}` | the shared port restarted; the client re-attaches by itself |

### Flood control and reading by id

TDLib waits out short FLOOD_WAITs before answering (for user sessions up to about a minute),
so give history requests long timeouts: `ExTDLib.call(client, request, 120_000)`. Longer
waits come back as `{:error, %ExTDLib.Error{code: 429, retry_after: seconds}}`.

Bots cannot use `getChatHistory`; they read by message id. Telegram allows about 300 ids per
30 s per session. `ExTDLib.Messages.get_by_ids/4` sends chunks of 100, paces them with a
per-client sliding window and on an error returns what it read plus the ids left:

```elixir
ids = Enum.map(14_000..14_299, &ExTDLib.Messages.from_server_id/1)

case ExTDLib.Messages.get_by_ids(bot, chat_id, ids) do
  {:ok, messages} -> messages
  {:error, %ExTDLib.Error{retry_after: s}, %{messages: done, next_ids: rest}} -> {:snooze, s + 1}
end
```

### Telemetry

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:ex_tdlib, :request, :stop]` | `duration` | `client`, `method`, `status` (`:ok`/`:error`/`:timeout`), `error_code` |
| `[:ex_tdlib, :update]` | `count` | `client`, `type` |
| `[:ex_tdlib, :auth_state]` | `count` | `client`, `state` |
| `[:ex_tdlib, :port, :start]` / `[:ex_tdlib, :port, :exit]` | `system_time` / `status` | `os_pid` / `clients` |

No message content, phone numbers, codes or passwords are logged or put into telemetry.

## Testing

```sh
mix test                                   # unit tests against a fake port (needs OTP 27+)
EX_TDLIB_INTEGRATION=1 mix test            # real tdlib_port, Telegram test DC
```

The integration tests log in on the test DC up to the code step. They use
`TG_TEST_API_ID`/`TG_TEST_API_HASH` if set, otherwise the public test credentials from
TDLib's own test suite (valid on the test DC only).

## Versions

| ex_tdlib | tdlib_port | TDLib |
|----------|------------|-------|
| 0.1.0 | 0.1.0 | 1.8.71 (`f10611ee`) |

The API schema (`priv/td_api.tl`) is taken from the same TDLib commit;
`ExTDLib.Schema.tdlib_version/0` reports it.

## License

MIT, see [LICENSE](https://github.com/prtngn/ex_tdlib/blob/main/LICENSE). This is a new implementation, not derived from earlier
`ex_tdlib`/`tdlib` packages. `priv/td_api.tl` is part of TDLib and is distributed under the
Boost Software License 1.0 (`priv/TD_API_LICENSE_1_0.txt`); prebuilt binaries include TDLib
(BSL-1.0), OpenSSL (Apache-2.0) and zlib, whose notices ship inside the archives.
