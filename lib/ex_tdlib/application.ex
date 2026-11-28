defmodule ExTDLib.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: ExTDLib.Registry},
      ExTDLib.PortServer,
      {DynamicSupervisor, name: ExTDLib.ClientSupervisor, strategy: :one_for_one, max_restarts: 100, max_seconds: 60}
    ]

    # Clients survive port restarts (they re-attach), so the port server may restart often
    # without taking the clients down.
    Supervisor.start_link(children, strategy: :one_for_one, max_restarts: 20, max_seconds: 60, name: ExTDLib.Supervisor)
  end
end
