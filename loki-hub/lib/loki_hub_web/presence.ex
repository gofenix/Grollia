defmodule LokiHubWeb.Presence do
  use Phoenix.Presence, otp_app: :loki_hub, pubsub_server: LokiHub.PubSub
end
