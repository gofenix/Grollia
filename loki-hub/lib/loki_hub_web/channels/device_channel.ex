defmodule LokiHubWeb.DeviceChannel do
  use Phoenix.Channel, log_handle_in: false
  alias LokiHub.{DeviceRegistry, DuplexSession, Pairing, Protocol}

  def join("device:session:" <> s, _, socket) do
    case Pairing.authenticate(socket.assigns.token) do
      {:ok, %{session_id: ^s, device_id: id}} ->
        DeviceRegistry.register(s, id)
        {:ok, socket}

      _ ->
        {:error, %{reason: "unauthorized"}}
    end
  end

  def handle_in(event, p, socket) do
    with :ok <- Protocol.validate(event, p),
         {:ok, result} <-
           DuplexSession.route(socket.assigns.device.session_id, socket.assigns.token, p) do
      {:reply, {:ok, result}, socket}
    else
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  def handle_info({:event, p}, socket) do
    push(socket, p["type"], p)
    {:noreply, socket}
  end

  def handle_info(:revoked, socket), do: {:stop, :normal, socket}

  def terminate(_, socket) do
    d = socket.assigns.device
    DuplexSession.disconnect(d.session_id, d.device_id)
  end
end
