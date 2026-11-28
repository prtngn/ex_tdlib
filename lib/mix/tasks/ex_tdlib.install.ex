defmodule Mix.Tasks.ExTdlib.Install do
  @shortdoc "Downloads the prebuilt tdlib_port binary"
  @moduledoc """
  Downloads the prebuilt `tdlib_port` (TDLib #{ExTDLib.Schema.tdlib_version()}) from GitHub
  Releases, verifies its SHA-256 against `checksums.exs` shipped with the library and
  installs it.

      mix ex_tdlib.install [--target x86_64-linux-gnu] [--dest PATH] [--force]

  Options:

    * `--target` — one of #{Enum.join(ExTDLib.Native.targets(), ", ")}; defaults to the
      current machine;
    * `--dest` — where to put the binary (default: `priv/native/tdlib_port` of `:ex_tdlib`,
      which is what `ExTDLib.Native.port_path/0` looks at). When installing elsewhere set
      `config :ex_tdlib, port_path: ...` or `EX_TDLIB_PORT_PATH` at runtime;
    * `--force` — download even if the binary already exists.

  The `HTTPS_PROXY` environment variable is honoured. Mirrors can be used with
  `config :ex_tdlib, download_base_url: "https://mirror/releases/download"`.
  """

  use Mix.Task

  alias ExTDLib.Native

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [target: :string, dest: :string, force: :boolean])
    Mix.Task.run("app.config")

    target = opts[:target] || Native.current_target()
    dest = Path.expand(opts[:dest] || Native.default_port_path())

    unless target in Native.targets() do
      Mix.raise("No prebuilt tdlib_port for #{target}. Build it locally: see `mix help ex_tdlib.build`.")
    end

    if File.exists?(dest) and !opts[:force] do
      Mix.shell().info("tdlib_port already installed at #{dest} (use --force to replace)")
    else
      install(target, dest)
    end
  end

  defp install(target, dest) do
    name = Native.artifact_name(target)

    expected =
      Map.get(Native.checksums(), name) ||
        Mix.raise("No checksum for #{name} in checksums.exs; refusing to install an unverified binary")

    url = Native.artifact_url(target)
    Mix.shell().info("Downloading #{url}")
    body = download!(url)

    actual = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    if actual != expected do
      Mix.raise("Checksum mismatch for #{name}: expected #{expected}, got #{actual}")
    end

    {:ok, files} = :erl_tar.extract({:binary, body}, [:compressed, :memory])

    binary =
      Enum.find_value(files, fn {path, data} -> if Path.basename(to_string(path)) == "tdlib_port", do: data end) ||
        Mix.raise("#{name} does not contain tdlib_port")

    File.mkdir_p!(Path.dirname(dest))
    tmp = dest <> ".tmp"
    File.write!(tmp, binary)
    File.chmod!(tmp, 0o755)
    File.rename!(tmp, dest)
    Mix.shell().info("Installed tdlib_port (TDLib #{ExTDLib.Schema.tdlib_version()}, #{target}) to #{dest}")
  end

  defp download!(url) do
    # Mix prunes the code path to the project's applications; add what the download needs.
    Enum.each([:crypto, :public_key, :ssl, :inets], &Mix.ensure_application!/1)
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])
    configure_proxy()

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(:get, {String.to_charlist(url), []}, [ssl: ssl, autoredirect: true, timeout: 300_000],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _headers, body}} -> body
      {:ok, {{_, status, _}, _, _}} -> Mix.raise("Download failed: HTTP #{status} for #{url}")
      {:error, reason} -> Mix.raise("Download failed: #{inspect(reason)}")
    end
  end

  defp configure_proxy do
    with proxy when is_binary(proxy) <- System.get_env("HTTPS_PROXY") || System.get_env("https_proxy"),
         %URI{host: host, port: port} when is_binary(host) <- URI.parse(proxy) do
      :httpc.set_options(https_proxy: {{String.to_charlist(host), port}, []})
    end
  end
end
