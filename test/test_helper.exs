if System.get_env("EX_TDLIB_INTEGRATION") in ["1", "true"] do
  Application.put_env(:ex_tdlib, :port_path, System.get_env("EX_TDLIB_PORT_PATH") || ExTDLib.Native.default_port_path())
  ExUnit.start(include: [:integration], exclude: [:test])
else
  ExUnit.start(exclude: [:integration])
end
