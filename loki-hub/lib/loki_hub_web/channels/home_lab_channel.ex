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

      {:ok, assign(socket, snapshot: nil, voice: nil, dictations: %{}, device: d)}
    else
      _ -> {:error, %{reason: "unauthorized_or_connected"}}
    end
  end

  def handle_in(event, payload, socket) do
    with {:ok, d} <- Pairing.authenticate(socket.assigns.token),
         true <- allowed?(d.device_kind, event, payload) do
      if String.starts_with?(event, "voice.") do
        voice(d, event, payload, socket)
      else
        targets = peers(d)

        if targets == [] and d.device_kind == "android_phone" do
          {:reply, {:error, %{reason: "offline"}}, socket}
        else
          for pid <- targets, do: send(pid, {:relay, event, payload})

          socket =
            if event == "jobs.snapshot", do: assign(socket, :snapshot, payload), else: socket

          {:reply, {:ok, %{}}, socket}
        end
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

  # Dictation is independent of a call. Route each result only to the
  # originating phone, including when multiple phones share the same Mac.
  defp voice(d, "voice.transcribe_" <> _ = event, p, socket) do
    with [mac | _] <- peers(d) do
      {:reply, GenServer.call(mac, {:dictation, event, p}), socket}
    else
      [] -> {:reply, {:error, %{reason: "offline"}}, socket}
    end
  catch
    :exit, _ -> {:reply, {:error, %{reason: "offline"}}, socket}
  end

  defp voice(_, "voice.transcript" = event, %{"request_id" => id} = p, socket) do
    case socket.assigns.dictations[id] do
      {phone, timer} ->
        Process.cancel_timer(timer)
        send(phone, {:relay, event, p})

        {:reply, {:ok, %{}},
         assign(socket, :dictations, Map.delete(socket.assigns.dictations, id))}

      nil ->
        {:reply, {:ok, %{ignored: true}}, socket}
    end
  end

  # Bind a call to one pair of channel processes. A second paired phone must
  # never receive the caller's audio or take over its session.
  defp voice(%{device_kind: "android_phone"} = d, "voice.start", p, socket) do
    with nil <- socket.assigns.voice,
         [mac | _] <- peers(d),
         {:ok, _} <- Registry.register(LokiHub.Registry, {:voice, d.session_id}, self()) do
      send(mac, {:call, self(), p})
      {:reply, {:ok, %{}}, bind(socket, mac, p)}
    else
      [] -> {:reply, {:error, %{reason: "offline"}}, socket}
      _ -> {:reply, {:error, %{reason: "busy"}}, socket}
    end
  end

  defp voice(
         _,
         event,
         %{"voice_session_id" => id} = p,
         %{assigns: %{voice: {id, peer, _}}} = socket
       ) do
    send(peer, {:voice, self(), event, p})
    {:reply, {:ok, %{}}, maybe_end(socket, event, p)}
  end

  defp voice(_, event, _, %{assigns: %{voice: nil}} = socket)
       when event in ~w(voice.audio voice.stop voice.barge_in),
       do: {:reply, {:ok, %{ignored: true}}, socket}

  defp voice(_, _, _, socket), do: {:reply, {:error, %{reason: "invalid_session"}}, socket}

  defp bind(socket, peer, p),
    do: assign(socket, :voice, {p["voice_session_id"], peer, Process.monitor(peer)})

  defp maybe_end(socket, "voice.stop", _), do: unbind(socket)

  defp maybe_end(socket, "voice.state", %{"phase" => phase}) when phase in ["ended", "error"],
    do: unbind(socket)

  defp maybe_end(socket, _, _), do: socket

  defp unbind(socket) do
    {_, _, ref} = socket.assigns.voice
    Process.demonitor(ref, [:flush])
    Registry.unregister(LokiHub.Registry, {:voice, socket.assigns.device.session_id})
    assign(socket, :voice, nil)
  end

  def handle_call({:dictation, event, %{"request_id" => id} = p}, {phone, _}, socket) do
    active = socket.assigns.dictations
    owner = active[id]

    cond do
      not match?({:ok, _}, Pairing.authenticate(socket.assigns.token)) ->
        {:reply, {:error, %{reason: "offline"}}, socket}

      (owner != nil and not match?({^phone, _}, owner)) or
          (owner == nil and map_size(active) >= 2) ->
        {:reply, {:error, %{reason: "busy"}}, socket}

      true ->
        if owner, do: Process.cancel_timer(elem(owner, 1))
        push(socket, event, p)

        updated =
          if event == "voice.transcribe_cancel" do
            Map.delete(active, id)
          else
            timer = :erlang.start_timer(60_000, self(), {:dictation, id})
            Map.put(active, id, {phone, timer})
          end

        {:reply, {:ok, %{}}, assign(socket, :dictations, updated)}
    end
  end

  def handle_info({:timeout, timer, {:dictation, id}}, socket) do
    case socket.assigns.dictations[id] do
      {_, ^timer} ->
        push(socket, "voice.transcribe_cancel", %{"request_id" => id})
        {:noreply, assign(socket, :dictations, Map.delete(socket.assigns.dictations, id))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:call, peer, p}, socket) do
    socket =
      if socket.assigns.voice do
        {id, _, _} = socket.assigns.voice
        push(socket, "voice.stop", %{"voice_session_id" => id})
        unbind(socket)
      else
        socket
      end

    handle_info({:relay, "voice.start", p}, bind(socket, peer, p))
  end

  def handle_info(
        {:voice, peer, event, %{"voice_session_id" => id} = p},
        %{assigns: %{voice: {id, peer, _}}} = socket
      ) do
    handle_info({:relay, event, p}, maybe_end(socket, event, p))
  end

  def handle_info({:voice, _, _, _}, socket), do: {:noreply, socket}

  def handle_info({:DOWN, ref, :process, peer, _}, %{assigns: %{voice: {id, peer, ref}}} = socket) do
    if socket.assigns.device.device_kind == "mac_desktop" do
      push(socket, "voice.stop", %{"voice_session_id" => id})
    else
      push(socket, "voice.state", %{"voice_session_id" => id, "phase" => "ended"})
    end

    {:noreply, unbind(socket)}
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

  defp allowed?(
         "android_phone",
         "voice.transcribe_chunk",
         %{"request_id" => id, "sample_rate" => 16000, "pcm16_base64" => b, "seq" => seq} = p
       ),
       do: map_size(p) == 4 and voice_id?(id) and is_integer(seq) and seq in 0..120 and pcm?(b)

  defp allowed?(
         "android_phone",
         "voice.transcribe_commit",
         %{"request_id" => id, "sample_rate" => 16000} = p
       ),
       do: map_size(p) == 2 and voice_id?(id)

  defp allowed?("android_phone", "voice.transcribe_cancel", %{"request_id" => id} = p),
    do: map_size(p) == 1 and voice_id?(id)

  defp allowed?("mac_desktop", "voice.transcript", %{"request_id" => id, "text" => text} = p),
    do:
      voice_id?(id) and is_binary(text) and byte_size(text) <= 65536 and
        (map_size(p) == 2 or
           (map_size(p) == 3 and text == "" and valid?(p["error"]) and
              byte_size(p["error"]) <= 256))

  defp allowed?(kind, "voice." <> event, %{"voice_session_id" => id} = payload) do
    voice_id?(id) and voice_payload?(kind, event, Map.delete(payload, "voice_session_id"))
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

  defp voice_id?(id),
    do: valid?(id) and byte_size(id) <= 128 and Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, id)

  defp pcm?(s) when is_binary(s) and byte_size(s) in 1..65536 do
    case Base.decode64(s) do
      {:ok, bytes} -> rem(byte_size(bytes), 2) == 0
      _ -> false
    end
  end

  defp pcm?(_), do: false
  defp optional(p, key, check), do: not Map.has_key?(p, key) or check.(p[key])

  defp voice_payload?("android_phone", "start", %{"thread_id" => t, "sample_rate" => 16000} = p),
    do: map_size(p) == 2 and voice_id?(t)

  defp voice_payload?(
         "android_phone",
         "audio",
         %{"pcm16_base64" => b, "sample_rate" => 16000} = p
       ),
       do: map_size(p) == 2 and pcm?(b)

  defp voice_payload?("android_phone", "stop", p), do: map_size(p) == 0

  defp voice_payload?("android_phone", "barge_in", %{"audio_end_ms" => ms} = p),
    do:
      is_integer(ms) and ms in 0..2_147_483_647 and
        Map.keys(p) -- ~w(audio_end_ms item_id pre_buffer_base64) == [] and
        optional(p, "item_id", &voice_id?/1) and
        (p["pre_buffer_base64"] in [nil, ""] or pcm?(p["pre_buffer_base64"]))

  defp voice_payload?("mac_desktop", "state", %{"phase" => phase} = p),
    do:
      phase in ~w(connecting listening thinking speaking held ended error) and
        Map.keys(p) -- ~w(phase error) == [] and optional(p, "error", &valid?/1)

  defp voice_payload?("mac_desktop", "caption", %{"role" => r, "text" => t, "final" => f} = p),
    do:
      map_size(p) == 3 and r in ~w(user agent) and is_binary(t) and byte_size(t) <= 65536 and
        is_boolean(f)

  defp voice_payload?(
         "mac_desktop",
         "agent_audio",
         %{"pcm16_base64" => b, "sample_rate" => 24000, "generation" => g} = p
       ),
       do:
         is_integer(g) and g in 0..2_147_483_647 and
           Map.keys(p) -- ~w(pcm16_base64 sample_rate generation item_id) == [] and
           optional(p, "item_id", &voice_id?/1) and pcm?(b)

  defp voice_payload?(_, _, _), do: false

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
