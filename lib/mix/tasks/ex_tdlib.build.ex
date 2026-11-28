defmodule Mix.Tasks.ExTdlib.Build do
  @shortdoc "Builds tdlib_port locally against a TDLib install"
  @moduledoc """
  Builds `tdlib_port` from `c_src/` against a static TDLib #{ExTDLib.Schema.tdlib_version()}
  installation and installs it where `ExTDLib.Native.port_path/0` looks by default.

      mix ex_tdlib.build --tdlib-dir PATH [--dest PATH]

  `--tdlib-dir` (or the `TDLIB_DIR` environment variable) is a TDLib install prefix: either
  built with `scripts/build_tdlib.sh` (needs cmake, gperf, a C++17 compiler, OpenSSL and
  zlib headers; 30-60 minutes and ~4 GB RAM per compile job), or unpacked from the
  `tdlib-#{ExTDLib.Schema.tdlib_version()}-<target>.tar.gz` asset of the GitHub release.
  Requires `cmake` and a C++ compiler.
  """

  use Mix.Task

  @impl true
  def run(args) do
    {opts, _} = OptionParser.parse!(args, strict: [tdlib_dir: :string, dest: :string])
    Mix.Task.run("app.config")

    tdlib_dir =
      (opts[:tdlib_dir] || System.get_env("TDLIB_DIR") ||
         Mix.raise("Pass --tdlib-dir or set TDLIB_DIR to a TDLib install prefix"))
      |> Path.expand()

    dest = Path.expand(opts[:dest] || ExTDLib.Native.default_port_path())
    src = Path.expand("../../../c_src", __DIR__)
    build = Path.join(Mix.Project.build_path(), "tdlib_port_build")

    cmake!(["-S", src, "-B", build, "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_PREFIX_PATH=#{tdlib_dir}"])
    cmake!(["--build", build, "--parallel"])

    File.mkdir_p!(Path.dirname(dest))
    File.cp!(Path.join(build, "tdlib_port"), dest)
    File.chmod!(dest, 0o755)
    Mix.shell().info("Built tdlib_port into #{dest}")
  end

  defp cmake!(args) do
    case System.cmd("cmake", args, into: IO.stream(:stdio, :line), stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> Mix.raise("cmake #{Enum.join(args, " ")} failed with status #{status}")
    end
  end
end
