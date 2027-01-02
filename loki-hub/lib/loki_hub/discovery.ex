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

    %{
      ok: true,
      host_name: to_string(:net_adm.localhost()),
      port: port,
      reachable_urls: urls(:inet.getifaddrs(), port),
      paired_device_count: Enum.count(devices, &(&1.device_kind == "android_phone")),
      online_devices: Enum.map(online, &Map.take(&1, [:device_id, :device_name, :device_kind]))
    }
  end

  def urls({:ok, interfaces}, port) do
    for {name, opts} <- interfaces,
        :up in opts[:flags],
        String.starts_with?(to_string(name), ["en", "utun", "tailscale", "eth", "wl"]),
        {:addr, {a, b, _, _} = ip} <- opts,
        a == 10 or (a == 172 and b in 16..31) or (a == 192 and b == 168) or
          (a == 100 and b in 64..127),
        uniq: true,
        do: "http://#{:inet.ntoa(ip)}:#{port}"
  end

  def urls(_, _), do: []
end
