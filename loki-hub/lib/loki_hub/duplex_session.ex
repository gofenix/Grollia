defmodule LokiHub.DuplexSession do
  use GenServer, restart: :temporary
  alias LokiHub.{Pairing, DeviceRegistry}

  def start_link(s),
    do: GenServer.start_link(__MODULE__, s, name: {:via, Registry, {LokiHub.Registry, s}})

  defp server(s) do
    case Registry.lookup(LokiHub.Registry, s) do
      [{pid, _}] ->
        pid

      [] ->
        case DynamicSupervisor.start_child(LokiHub.Sessions, {__MODULE__, s}) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  def route(s, token, p), do: GenServer.call(server(s), {:route, token, p})
  def disconnect(s, id), do: GenServer.call(server(s), {:disconnect, id})
  def revoke(s, id), do: GenServer.call(server(s), {:revoke, id})
  def devices(s), do: GenServer.call(server(s), :devices)
  def receipt(s, id), do: GenServer.call(server(s), {:receipt, id})

  def init(s),
    do:
      {:ok,
       %{
         id: s,
         peers: %{},
         hellos: %{},
         leases: %{},
         receipts: [],
         preempts: %{},
         generations: %{}
       }}

  def handle_call(:devices, _, st) do
    st = expire(st)

    devices =
      for d <- Pairing.devices(st.id) do
        info = DeviceRegistry.get(st.id, d.device_id)

        Map.merge(d, Map.drop(info, [:pid]))
        |> Map.merge(%{
          # LokiHost joins only the chat channel. Desktop control still requires a duplex peer.
          online:
            Map.has_key?(st.peers, d.device_id) or
              Registry.lookup(LokiHub.Registry, {:home, st.id, d.device_id}) != [],
          active_lease: st.leases[d.device_id]
        })
      end

    {:reply, devices, st}
  end

  def handle_call({:receipt, id}, _, st),
    do: {:reply, Enum.find(st.receipts, &(&1["action_id"] == id)), st}

  def handle_call({:revoke, id}, _, st) do
    if pid = st.peers[id], do: send(pid, :revoked)
    {:reply, :ok, drop(st, id)}
  end

  def handle_call({:disconnect, id}, {pid, _}, st) do
    {:reply, :ok, if(st.peers[id] == pid, do: drop(st, id), else: st)}
  end

  def handle_call({:route, token, p}, {pid, _}, st) do
    st = expire(st)
    s = st.id
    src = p["source_device_id"]
    info = DeviceRegistry.get(s, src)

    with {:ok, %{session_id: ^s, device_id: ^src} = device} <- Pairing.authenticate(token),
         ^s <- p["session_id"] do
      cond do
        p["type"] == "device.hello" ->
          hello(st, device, pid, info, p)

        st.peers[src] != pid or info.pid != pid or
          not DeviceRegistry.current?(s, src, pid) or
            Map.get(p, "connection_epoch", info.connection_epoch) != info.connection_epoch ->
          error(st, :stale_epoch)

        true ->
          dispatch(st, p["type"], src, p["device_id"], p)
      end
    else
      _ -> error(st, :unauthorized)
    end
  end

  defp hello(st, d, pid, info, p) do
    id = d.device_id
    epoch = p["connection_epoch"]

    cond do
      id != p["device_id"] or d.device_kind != p["device_kind"] ->
        error(st, :unauthorized)

      info.connection_epoch != nil and
          (epoch < info.connection_epoch or (epoch == info.connection_epoch and info.pid != pid)) ->
        error(st, :stale_epoch)

      true ->
        st =
          if old = st.peers[id] do
            if old != pid, do: send(old, :revoked)
            if old != pid or epoch != info.connection_epoch, do: drop(st, id), else: st
          else
            st
          end

        unless st.peers[id], do: Process.monitor(pid)

        DeviceRegistry.put(st.id, id, %{
          pid: pid,
          connection_epoch: epoch,
          capabilities: p["capabilities"],
          display: p["display"]
        })

        # A late joiner missed the first member's hello.
        unless st.peers[id] do
          for {other, hello} <- st.hellos do
            send(pid, {:event, Map.put(hello, "generation", Map.get(st.generations, other, 0))})
          end
        end

        st = put_in(st.hellos[id], p)
        broadcast(st, id, p)
        ok(remember_generation(put_in(st.peers[id], pid), id, p))
    end
  end

  defp dispatch(st, "device.capabilities_changed", id, id, p) do
    info = DeviceRegistry.get(st.id, id)
    DeviceRegistry.put(st.id, id, %{info | capabilities: p["capabilities"]})
    broadcast(st, id, p)
    ok(remember_generation(put_in(st.hellos[id]["capabilities"], p["capabilities"]), id, p))
  end

  defp dispatch(st, "device.preempt", src, target, p) do
    if st.peers[target] do
      broadcast(st, src, p)
      st = if src == target, do: remember_generation(st, src, p), else: st
      ok(preempt(st, target, p))
    else
      error(st, :offline)
    end
  end

  defp dispatch(st, event, src, target, p)
       when event in ["action.receipt", "observation.snapshot", "observation.delta"] do
    if target == src or st.peers[target] do
      # Addressed observations and receipts are private to their requester.
      if target == src, do: broadcast(st, src, p), else: send(st.peers[target], {:event, p})

      st = remember_generation(st, src, p)

      if event == "action.receipt",
        do: ok(%{st | receipts: [p | Enum.take(st.receipts, 255)]}),
        else: ok(st)
    else
      error(st, :offline)
    end
  end

  defp dispatch(st, event, src, target, p) do
    lease = st.leases[target]
    owns = lease != nil and lease.holder_device_id == src and lease.lease_id == p["lease_id"]

    cond do
      !st.peers[target] ->
        error(st, :offline)

      event == "lease.acquire" and lease != nil and lease.holder_device_id != src ->
        error(st, :lease_conflict)

      event == "lease.acquire" ->
        ttl = Application.get_env(:loki_hub, :lease_ms, 30_000)
        lease = %{lease_id: Pairing.id(), holder_device_id: src, expires_at_ms: now() + ttl}
        Process.send_after(self(), :expire, ttl)

        grant =
          envelope(st, "lease.granted", src, target)
          |> Map.merge(Map.new(lease, fn {k, v} -> {Atom.to_string(k), v} end))

        send(st.peers[src], {:event, grant})
        if src != target, do: send(st.peers[target], {:event, grant})
        {:reply, {:ok, grant}, put_in(st.leases[target], lease)}

      event in ["lease.release", "device.command"] and not owns ->
        error(st, :invalid_lease)

      event == "lease.release" ->
        if src != target, do: send(st.peers[target], {:event, p})
        ok(%{st | leases: Map.delete(st.leases, target)})

      event in ["device.command", "observation.request"] ->
        send(st.peers[target], {:event, p})
        ok(st)

      true ->
        error(st, :unauthorized)
    end
  end

  def handle_info({:DOWN, _, :process, pid, _}, st) do
    case Enum.find(st.peers, fn {_, peer} -> peer == pid end) do
      nil -> {:noreply, st}
      {id, _} -> {:noreply, drop(st, id)}
    end
  end

  def handle_info(:expire, st), do: {:noreply, expire(st)}

  defp expire(st) do
    Enum.reduce(st.leases, st, fn {id, l}, acc ->
      if l.expires_at_ms <= now(), do: synthetic(acc, id, "lease_expired"), else: acc
    end)
  end

  defp drop(st, id) do
    if st.peers[id] do
      info = DeviceRegistry.get(st.id, id)
      DeviceRegistry.put(st.id, id, %{info | pid: nil})

      st = %{
        st
        | peers: Map.delete(st.peers, id),
          hellos: Map.delete(st.hellos, id),
          leases: Map.reject(st.leases, fn {_, l} -> l.holder_device_id == id end)
      }

      synthetic(st, id, "connection_lost")
    else
      st
    end
  end

  # Commands carry the controller's expectation, never an authoritative generation.
  defp remember_generation(st, id, %{"generation" => generation}),
    do: put_in(st.generations[id], generation)

  defp remember_generation(st, _, _), do: st

  defp synthetic(st, id, reason) do
    p =
      envelope(st, "device.preempt", id, id)
      |> Map.merge(%{
        "reason" => reason,
        "released_inputs" => [],
        "generation" => Map.get(st.generations, id, 0)
      })

    broadcast(st, nil, p)
    preempt(st, id, p)
  end

  defp preempt(st, id, p) do
    leases = if p["reason"] == "voice_soft_hold", do: st.leases, else: Map.delete(st.leases, id)
    %{st | leases: leases, preempts: Map.put(st.preempts, id, p)}
  end

  defp envelope(st, event, src, id),
    do: %{
      "v" => 1,
      "session_id" => st.id,
      "message_id" => Pairing.id(),
      "type" => event,
      "source_device_id" => src,
      "device_id" => id
    }

  defp broadcast(st, src, %{"type" => "device.preempt"} = p) do
    for {id, pid} <- st.peers, id != src, do: DeviceRegistry.preempt(st.id, id, pid, p)
  end

  defp broadcast(st, src, p) do
    for {id, pid} <- st.peers, id != src, do: send(pid, {:event, p})
  end

  defp now, do: System.system_time(:millisecond)
  defp ok(st), do: {:reply, {:ok, %{}}, st}
  defp error(st, reason), do: {:reply, {:error, reason}, st}
end
