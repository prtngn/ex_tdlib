defmodule ExTDLib.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/prtngn/ex_tdlib"

  def project do
    [
      app: :ex_tdlib,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Elixir client for TDLib (Telegram Database Library) over a multiplexing port",
      package: package(),
      docs: docs(),
      source_url: @source_url,
      elixirc_options: [no_warn_undefined: [:httpc, :public_key]]
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {ExTDLib.Application, []}
    ]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.0"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "TDLib" => "https://github.com/tdlib/td"},
      files: ~w(lib priv/td_api.tl priv/TD_API_LICENSE_1_0.txt c_src/tdlib_port.cpp c_src/CMakeLists.txt
                scripts/build_tdlib.sh checksums.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"],
      groups_for_modules: [
        Authorization: [ExTDLib.Auth, ExTDLib.Handler],
        Data: [ExTDLib.Codec, ExTDLib.Schema, ExTDLib.TL, ExTDLib.Error, ExTDLib.Messages],
        Native: [ExTDLib.Native, ExTDLib.PortServer]
      ]
    ]
  end
end
