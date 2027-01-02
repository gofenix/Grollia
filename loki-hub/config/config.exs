import Config

config :loki_hub, LokiHubWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  pubsub_server: LokiHub.PubSub,
  render_errors: [formats: [json: LokiHubWeb.ErrorJSON], layout: false],
  server: config_env() != :test

config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["token", "pair_code"]
if config_env() == :test, do: config(:logger, level: :warning)
