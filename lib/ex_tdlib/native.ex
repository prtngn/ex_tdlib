defmodule ExTDLib.Native do
  @moduledoc """
  Locating, downloading and verifying the `tdlib_port` executable.

  `tdlib_port` is a small C++ program statically linked with TDLib
  #{ExTDLib.Schema.tdlib_version()}. Prebuilt binaries for Linux (x86_64, aarch64; glibc)
  are published in GitHub Releases and fetched with `mix ex_tdlib.install`; it can also be
  built locally with `mix ex_tdlib.build`.

  The path is resolved at runtime, in this order:

    1. `config :ex_tdlib, port_path: "/path/to/tdlib_port"` (e.g. in `config/runtime.exs`);
    2. the `EX_TDLIB_PORT_PATH` environment variable;
    3. `priv/native/tdlib_port` of the `:ex_tdlib` application.
  """

  @port_version "0.1.0"
  @base_url "https://github.com/prtngn/ex_tdlib/releases/download"
  @targets ~w(x86_64-linux-gnu aarch64-linux-gnu)

  @doc "Version of the port program (independent of the library version)."
  @spec port_version() :: String.t()
  def port_version, do: @port_version

  @doc "Targets with prebuilt binaries."
  @spec targets() :: [String.t()]
  def targets, do: @targets

  @doc "Path to the `tdlib_port` executable that will be started."
  @spec port_path() :: String.t()
  def port_path do
    Application.get_env(:ex_tdlib, :port_path) ||
      System.get_env("EX_TDLIB_PORT_PATH") ||
      default_port_path()
  end

  @doc "Where `mix ex_tdlib.install` and `mix ex_tdlib.build` put the binary by default."
  @spec default_port_path() :: String.t()
  def default_port_path do
    Path.join([to_string(:code.priv_dir(:ex_tdlib)), "native", "tdlib_port"])
  end

  @doc "The target triple of the current machine, e.g. `\"x86_64-linux-gnu\"`."
  @spec current_target() :: String.t()
  def current_target do
    arch =
      :erlang.system_info(:system_architecture)
      |> to_string()
      |> String.split("-")
      |> hd()

    os =
      case :os.type() do
        {:unix, :linux} -> "linux-gnu"
        {:unix, :darwin} -> "apple-darwin"
        {family, name} -> "#{family}-#{name}"
      end

    arch =
      case arch do
        "arm64" -> "aarch64"
        "amd64" -> "x86_64"
        other -> other
      end

    "#{arch}-#{os}"
  end

  @doc "Release asset name for a target."
  @spec artifact_name(String.t()) :: String.t()
  def artifact_name(target) do
    "tdlib_port-#{@port_version}-tdlib-#{ExTDLib.Schema.tdlib_version()}-#{target}.tar.gz"
  end

  @doc "Release tag the prebuilt binaries are published under."
  @spec release_tag() :: String.t()
  def release_tag, do: "port-v#{@port_version}"

  @doc "Download URL of the prebuilt port for a target."
  @spec artifact_url(String.t()) :: String.t()
  def artifact_url(target) do
    base = Application.get_env(:ex_tdlib, :download_base_url, @base_url)
    "#{base}/#{release_tag()}/#{artifact_name(target)}"
  end

  @checksums_path Path.expand("../../checksums.exs", __DIR__)

  @doc "Known SHA-256 checksums of release assets (from `checksums.exs` of the library source)."
  @spec checksums() :: %{optional(String.t()) => String.t()}
  def checksums do
    if File.exists?(@checksums_path) do
      {map, _binding} = Code.eval_file(@checksums_path)
      map
    else
      %{}
    end
  end
end
