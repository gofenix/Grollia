defmodule LokiHub.MixProject do
  use Mix.Project

  def project,
    do: [
      app: :loki_hub,
      version: "0.1.0",
      elixir: "~> 1.17",
      deps: [{:phoenix, "~> 1.8.0"}, {:bandit, "~> 1.6"}, {:jason, "~> 1.4"}]
    ]

  def application, do: [mod: {LokiHub.Application, []}, extra_applications: [:logger, :crypto]]
end
