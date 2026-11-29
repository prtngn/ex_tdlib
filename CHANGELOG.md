# Changelog

## 0.1.0 (unreleased)

First release of the rewrite (MIT). Not compatible with the AGPL `ex_tdlib` 0.0.x.

- `tdlib_port`: C++ port program over `td_json_client` (`td_create_client_id`,
  `td_send`, `td_receive`, `td_execute`) that multiplexes all clients of a node in one OS
  process; `{packet, 4}` framing; closes clients cleanly when the BEAM goes away.
- `ExTDLib.PortServer`: owns the port, routes output to clients, lazy start, restart by the
  supervisor.
- `ExTDLib.Client`: one supervised process per account, registered by name; `call/3` with
  `@extra` correlation and per-call timeouts; subscribers and `ExTDLib.Handler`; re-attaches
  and restores the session after a port restart; secrets redacted from process status
  (token, database key, the last message — request bodies, TDLib output — and the
  authorization object, which may hold a QR login link).
- `ExTDLib.Auth`: phone/code/2FA, QR, registration, email, bot token, log out.
- Mandatory TDLib database encryption (`:database_encryption_key`).
- Runtime configuration of the port path (`:port_path`, `EX_TDLIB_PORT_PATH`).
- `ExTDLib.Schema`/`ExTDLib.TL`: schema compiled from `td_api.tl` of TDLib 1.8.71;
  `int64` strings converted to integers; unknown types kept as maps.
- `ExTDLib.Error` with `retry_after` for flood waits; `ExTDLib.Messages.get_by_ids/4` for
  paced batched reads by message id (bots).
- Telemetry events for requests, updates, auth states and port restarts.
- Prebuilt TDLib 1.8.71 + port for Linux x86_64/aarch64 in GitHub Releases;
  `mix ex_tdlib.install` (SHA-256 verified), `mix ex_tdlib.build`, `scripts/build_tdlib.sh`.
