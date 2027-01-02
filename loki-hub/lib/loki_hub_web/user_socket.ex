defmodule LokiHubWeb.UserSocket do
  use Phoenix.Socket
  channel("homelab:main", LokiHubWeb.HomeLabChannel)
  channel("device:session:*", LokiHubWeb.DeviceChannel)

  def connect(%{"token" => token}, socket, _) do
    case LokiHub.Pairing.authenticate(token) do
      {:ok, d} -> {:ok, assign(socket, token: token, device: d)}
      _ -> :error
    end
  end

  def connect(_, _, _), do: :error
  def id(socket), do: "socket:" <> LokiHub.Pairing.digest(socket.assigns.token)
end
