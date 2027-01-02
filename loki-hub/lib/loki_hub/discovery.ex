defmodule LokiHub.Discovery do
  def info do
    port = LokiHubWeb.Endpoint.config(:http)[:port]
    devices = LokiHub.Pairing.all()

    online =
      Enum.filter(devices, fn d ->
        pid = LokiHub.DeviceRegistry.get(d.session_id, d.device_id).pid

        Registry.lookup(LokiHub.Registry, {:home, d.session_id, d.device_id}) != [] or
          (is_pid(pid) and Process.alive?(pid))
      end)

    endpoints = endpoints(:inet.getifaddrs(), port)

    %{
      ok: true,
      host_name: to_string(:net_adm.localhost()),
      port: port,
      reachable_urls: Enum.map(endpoints, & &1.url),
      endpoints: endpoints,
      paired_device_count: Enum.count(devices, &(&1.device_kind == "android_phone")),
      online_devices: Enum.map(online, &Map.take(&1, [:device_id, :device_name, :device_kind]))
    }
  end

  def urls(result, port), do: Enum.map(endpoints(result, port), & &1.url)

  def endpoints({:ok, interfaces}, port) do
    addresses =
      for {name, opts} <- interfaces,
          :up in opts[:flags],
          String.starts_with?(to_string(name), ["en", "utun", "tailscale", "eth", "wl"]),
          {:addr, {a, b, _, _} = ip} <- opts,
          a == 10 or (a == 172 and b in 16..31) or (a == 192 and b == 168) or
            (a == 100 and b in 64..127),
          uniq: true,
          do: {if(a == 100, do: "tailscale", else: "lan"), ip}

    for {kind, ip} <- Enum.sort(addresses),
        do: %{kind: kind, url: "http://#{:inet.ntoa(ip)}:#{port}"}
  end

  def endpoints(_, _), do: []
end
