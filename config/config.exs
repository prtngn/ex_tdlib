import Config

if config_env() == :test do
  # Unit tests run against a fake port; integration tests (EX_TDLIB_INTEGRATION=1)
  # switch to the real binary in test/test_helper.exs.
  config :ex_tdlib, port_path: Path.expand("../test/support/fake_port.escript", __DIR__)
end
