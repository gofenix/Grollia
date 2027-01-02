defmodule LokiHub.Application do
  use Application

  def start(_, _) do
    children = [
      {Phoenix.PubSub, name: LokiHub.PubSub},
      {Registry, keys: :unique, name: LokiHub.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: LokiHub.Sessions},
      LokiHub.DeviceRegistry,
      LokiHub.Pairing,
      LokiHubWeb.Presence,
      LokiHubWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: LokiHub.Supervisor)
  end
end
