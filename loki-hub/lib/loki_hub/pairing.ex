defmodule LokiHub.Pairing do
  use GenServer
  alias LokiHub.DuplexSession
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def init(_) do
    :ets.new(:pair_attempts, [:named_table, :private])
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {salt, rows} = LokiHub.StateStore.load()
    :ets.insert(__MODULE__, {:salt, salt})
    for {key, device} <- rows, do: index(key, device)
    schedule()
    {:ok, %{}}
  end

  def id, do: Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
  def start(params, ttl \\ 300_000), do: GenServer.call(__MODULE__, {:start, params, ttl})
  def invite(token), do: GenServer.call(__MODULE__, {:invite, token})
  def claim(params), do: claim(params, nil)
  def claim(params, ip), do: GenServer.call(__MODULE__, {:claim, params, ip})
  def revoke(token, device), do: GenServer.call(__MODULE__, {:revoke, token, device})

  def authenticate(token) when is_binary(token) do
    case :ets.lookup(__MODULE__, digest(token)) do
      [{_, device}] -> {:ok, device}
      [] -> {:error, :unauthorized}
    end
  end

  def authenticate(_), do: {:error, :unauthorized}

  def devices(session),
    do: :ets.select(__MODULE__, [{{:_, %{session_id: session}}, [], [{:element, 2, :"$_"}]}])

  defp lookup(session, id) do
    case :ets.lookup(__MODULE__, {session, id}) do
      [{_, token}] -> token
      [] -> nil
    end
  end

  def digest(token),
    do:
      :crypto.hash(:sha256, [:ets.lookup_element(__MODULE__, :salt, 2), token])
      |> Base.url_encode64()

  defp index(key, device) do
    :ets.insert(__MODULE__, [{key, device}, {{device.session_id, device.device_id}, key}])
  end

  defp entries, do: for({key, d} when is_binary(key) <- :ets.tab2list(__MODULE__), do: {key, d})
  def all, do: Enum.map(entries(), &elem(&1, 1))
  defp persist(rows), do: LokiHub.StateStore.save(:ets.lookup_element(__MODULE__, :salt, 2), rows)

  defp issue(device) do
    token = id()
    key = digest(token)
    persist([{key, device} | entries()])
    index(key, device)
    token
  end

  defp device(p, prefix, s) do
    with id when is_binary(id) and byte_size(id) in 1..256 <- p[prefix <> "device_id"],
         name when is_binary(name) and byte_size(name) in 1..256 <- p[prefix <> "device_name"],
         kind when kind in ["mac_desktop", "android_phone"] <- p["device_kind"] do
      {:ok, %{session_id: s, device_id: id, device_name: name, device_kind: kind}}
    else
      _ -> {:error, :invalid_device}
    end
  end

  defp code(codes) do
    c =
      Integer.to_string(:binary.decode_unsigned(:crypto.strong_rand_bytes(8)) |> rem(1_000_000))
      |> String.pad_leading(6, "0")

    if Map.has_key?(codes, c), do: code(codes), else: c
  end

  def handle_call({:start, p, ttl}, _, codes) do
    s = id()

    with {:ok, %{device_kind: "mac_desktop"} = host} <- device(p, "host_", s) do
      if p["host_only"] == "true" do
        {:reply, {:ok, %{device_token: issue(host), session_id: s}}, codes}
      else
        invite_reply(host, issue(host), ttl, codes)
      end
    else
      _ -> {:reply, {:error, :invalid_device}, codes}
    end
  end

  def handle_call({:invite, token}, _, codes) do
    case authenticate(token) do
      {:ok, %{device_kind: "mac_desktop"} = host} -> invite_reply(host, token, 300_000, codes)
      _ -> {:reply, {:error, :unauthorized}, codes}
    end
  end

  def handle_call({:claim, p, ip}, _, codes) do
    if ip && :ets.update_counter(:pair_attempts, ip, {2, 1}, {ip, 0}) > 20 do
      {:reply, {:error, :rate_limited}, codes}
    else
      claim_code(p, codes)
    end
  end

  def handle_call({:revoke, token, id}, _, codes) do
    with {:ok, %{session_id: s} = actor} <- authenticate(token),
         true <- actor.device_kind == "mac_desktop" or actor.device_id == id,
         target when is_binary(target) <- lookup(s, id) do
      persist(List.keydelete(entries(), target, 0))
      :ets.delete(__MODULE__, target)
      :ets.delete(__MODULE__, {s, id})
      DuplexSession.revoke(s, id)
      LokiHubWeb.Endpoint.broadcast("socket:" <> target, "disconnect", %{})

      {:reply, {:ok, %{revoked: true}},
       Map.reject(codes, fn {_, {host, _}} -> host.session_id == s and host.device_id == id end)}
    else
      _ -> {:reply, {:error, :unauthorized}, codes}
    end
  end

  defp claim_code(p, codes) do
    c = p["pair_code"]

    with {host, expires} <- codes[c],
         true <- expires > System.system_time(:millisecond),
         {:ok, peer} <- device(p, "", host.session_id),
         false <-
           peer.device_kind != "android_phone" or lookup(host.session_id, peer.device_id) != nil do
      {:reply,
       {:ok, %{device_token: issue(peer), session_id: host.session_id, paired_with: host}},
       Map.delete(codes, c)}
    else
      true -> {:reply, {:error, :invalid_device}, codes}
      {:error, _} = err -> {:reply, err, codes}
      _ -> {:reply, {:error, :unauthorized}, Map.delete(codes, c)}
    end
  end

  defp invite_reply(host, token, ttl, codes) do
    c = code(codes)
    expires = System.system_time(:millisecond) + ttl

    reply = %{
      pair_code: c,
      pair_token: id(),
      device_token: token,
      session_id: host.session_id,
      expires_at: DateTime.from_unix!(expires, :millisecond) |> DateTime.to_iso8601()
    }

    {:reply, {:ok, reply}, Map.put(codes, c, {host, expires})}
  end

  defp schedule, do: Process.send_after(self(), :sweep, 60_000)

  def handle_info(:sweep, codes) do
    :ets.delete_all_objects(:pair_attempts)
    schedule()
    now = System.system_time(:millisecond)
    {:noreply, Map.reject(codes, fn {_, {_, expiry}} -> expiry <= now end)}
  end
end
