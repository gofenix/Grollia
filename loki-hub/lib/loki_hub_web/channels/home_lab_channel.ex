defmodule LokiHubWeb.HomeLabChannel do
  use Phoenix.Channel, log_handle_in: false
  alias LokiHub.Pairing

  def join("homelab:main", _, socket) do
    with {:ok, d} <- Pairing.authenticate(socket.assigns.token),
         {:ok, _} <-
           Registry.register(LokiHub.Registry, {:home, d.session_id, d.device_id}, nil) do
      if d.device_kind == "android_phone" do
        for pid <- peers(d), do: send(pid, {:snapshot, self()})
      end

      {:ok, assign(socket, :snapshot, nil)}
    else
      _ -> {:error, %{reason: "unauthorized_or_connected"}}
    end
  end

  def handle_in(event, payload, socket) do
    with {:ok, d} <- Pairing.authenticate(socket.assigns.token),
         true <- allowed?(d.device_kind, event, payload) do
      targets = peers(d)

      if targets == [] and d.device_kind == "android_phone" do
        {:reply, {:error, %{reason: "offline"}}, socket}
      else
        for pid <- targets, do: send(pid, {:relay, event, payload})
        socket = if event == "jobs.snapshot", do: assign(socket, :snapshot, payload), else: socket
        {:reply, {:ok, %{}}, socket}
      end
    else
      _ -> {:reply, {:error, %{reason: "invalid_request"}}, socket}
    end
  end

  defp peers(d) do
    for peer <- Pairing.devices(d.session_id),
        peer.device_kind != d.device_kind,
        {pid, _} <- Registry.lookup(LokiHub.Registry, {:home, d.session_id, peer.device_id}),
        do: pid
  end

  def handle_info({:snapshot, pid}, socket) do
    if socket.assigns.snapshot, do: send(pid, {:relay, "jobs.snapshot", socket.assigns.snapshot})
    {:noreply, socket}
  end

  def handle_info({:relay, event, payload}, socket) do
    if match?({:ok, _}, Pairing.authenticate(socket.assigns.token)),
      do: push(socket, event, payload)

    {:noreply, socket}
  end

  defp allowed?("android_phone", "sync.request", p), do: is_map(p)

  defp allowed?("android_phone", "chat.send", %{"request_id" => id, "text" => text} = p),
    do: valid?(id) and valid_scope?(p) and valid_chat?(text, Map.get(p, "attachments", []))

  defp allowed?("android_phone", "jobs.control", %{"action" => a} = p),
    do:
      a in ~w(start steer pause resume cancel) and valid_scope?(p) and
        (is_nil(p["request_id"]) or valid?(p["request_id"])) and
        Enum.all?([p["job_id"], p["text"]], &(is_nil(&1) or valid?(&1)))

  defp allowed?("mac_desktop", event, p),
    do:
      is_map(p) and
        event in ~w(chat.delta chat.final chat.failed jobs.snapshot jobs.event bots.snapshot history.snapshot history.update)

  defp allowed?(_, _, _), do: false

  defp valid_chat?(text, []), do: valid?(text)

  defp valid_chat?(text, items)
       when is_binary(text) and byte_size(text) <= 65536 and is_list(items) and
              length(items) in 1..4 do
    Enum.all?(items, fn
      %{"name" => name, "mime" => mime, "data_base64" => data} ->
        valid?(name) and byte_size(name) <= 255 and name not in [".", ".."] and
          not String.contains?(name, ["/", "\\", <<0>>]) and
          is_binary(mime) and byte_size(mime) <= 255 and
          Regex.match?(~r{^(image|audio|text)/[^\s/]+$}, mime) and
          is_binary(data) and data != ""

      _ ->
        false
    end) and Enum.sum(Enum.map(items, &byte_size(&1["data_base64"]))) <= 2_500_000 and
      Enum.all?(items, &match?({:ok, _}, Base.decode64(&1["data_base64"])))
  end

  defp valid_chat?(_, _), do: false

  defp valid_scope?(p) do
    (is_nil(p["thread_id"]) or valid?(p["thread_id"])) and
      (is_nil(p["local"]) or is_boolean(p["local"]))
  end

  defp valid?(s), do: is_binary(s) and byte_size(s) in 1..65536 and String.trim(s) != ""
end
