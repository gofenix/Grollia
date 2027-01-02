defmodule LokiHubWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :loki_hub
  socket("/socket", LokiHubWeb.UserSocket, websocket: [check_origin: false], longpoll: false)
  plug(Plug.Parsers, parsers: [:json], json_decoder: Jason, length: 16384)
  plug(LokiHubWeb.Router)
end

defmodule LokiHubWeb.ErrorJSON do
  def render(template, _), do: %{error: Phoenix.Controller.status_message_from_template(template)}
end
