import Config

config :loki_hub, LokiHubWeb.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT", "4780"))],
  secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64))

state_path =
  if config_env() == :test do
    Path.join(
      System.tmp_dir!(),
      "homelab-#{Base.url_encode64(:crypto.strong_rand_bytes(16))}/state.json"
    )
  else
    System.get_env("LOKI_HUB_STATE_PATH", Path.expand("~/.loki/homelab/state.json"))
  end

config :loki_hub, :state_path, state_path
