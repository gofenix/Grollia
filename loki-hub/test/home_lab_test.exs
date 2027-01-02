defmodule LokiHub.HomeLabTest do
  use ExUnit.Case
  import Phoenix.ConnTest, except: [connect: 2]
  import Phoenix.ChannelTest
  import HubFixtures
  alias LokiHub.Pairing
  @endpoint LokiHubWeb.Endpoint

  defp join_lab(d) do
    {:ok, s} = connect(LokiHubWeb.UserSocket, %{"token" => d.device_token})
    {:ok, _, s} = subscribe_and_join(s, "homelab:main", %{})
    s
  end

  defp restart do
    :ok = Supervisor.terminate_child(LokiHub.Supervisor, Pairing)
    {:ok, _} = Supervisor.restart_child(LokiHub.Supervisor, Pairing)
  end

  test "chat-only LokiHost is online for the phone without a desktop lease" do
    {:ok, h} = Pairing.start(host())
    {:ok, _} = Pairing.claim(peer(h.pair_code))
    join_lab(h)
    devices = LokiHub.DuplexSession.devices(h.session_id)

    assert Enum.any?(
             devices,
             &(&1.device_kind == "mac_desktop" and &1.online and is_nil(&1.active_lease))
           )

    refute Enum.any?(devices, &(&1.device_kind == "android_phone" and &1.online))
  end

  test "desktop startup creates a durable host without a mobile invite" do
    {:ok, host} = Pairing.start(Map.put(host(), "host_only", "true"))
    refute Map.has_key?(host, :pair_code)
    restart()
    assert {:ok, invite} = Pairing.invite(host.device_token)
    assert invite.session_id == host.session_id
    assert {:ok, _} = Pairing.claim(peer(invite.pair_code))
  end

  test "tokens survive restart, revocations survive restart, pending invitations do not" do
    {:ok, h} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    {:ok, invite} = Pairing.invite(h.device_token)
    path = Application.fetch_env!(:loki_hub, :state_path)
    refute File.read!(path) =~ d.device_token
    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    restart()
    assert {:ok, %{session_id: s}} = Pairing.authenticate(d.device_token)
    assert s == h.session_id
    assert {:error, :unauthorized} = Pairing.claim(peer(invite.pair_code))
    assert {:ok, _} = Pairing.revoke(h.device_token, "android")
    restart()
    assert {:error, :unauthorized} = Pairing.authenticate(d.device_token)
  end

  test "discovery reports LAN and Tailscale IPv4, plus real online peers" do
    ips = [
      {~c"en0", [flags: [:up], addr: {192, 168, 1, 5}]},
      {~c"utun5", [flags: [:up], addr: {100, 90, 1, 2}]},
      {~c"lo0", [flags: [:up], addr: {127, 0, 0, 1}]}
    ]

    assert LokiHub.Discovery.endpoints({:ok, Enum.reverse(ips) ++ ips}, 4780) == [
             %{kind: "lan", url: "http://192.168.1.5:4780"},
             %{kind: "tailscale", url: "http://100.90.1.2:4780"}
           ]

    assert LokiHub.Discovery.urls({:ok, ips}, 4780) == [
             "http://192.168.1.5:4780",
             "http://100.90.1.2:4780"
           ]

    {:ok, h} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    join_lab(d)
    info = json_response(get(build_conn(), "/api/homelab/info"), 200)
    assert info["reachable_urls"] == Enum.map(info["endpoints"], & &1["url"])
    assert info["ok"] and info["paired_device_count"] > 0
    assert Enum.any?(info["online_devices"], &(&1["device_id"] == "android"))
    refute inspect(info) =~ h.session_id
  end

  test "private ranges and CGNAT boundaries are classified and public addresses omitted" do
    ips =
      for ip <- [
            {100, 128, 0, 0},
            {100, 127, 255, 254},
            {100, 64, 0, 1},
            {100, 63, 255, 254},
            {172, 32, 0, 1},
            {172, 31, 0, 1},
            {172, 16, 0, 1},
            {172, 15, 0, 1},
            {10, 0, 0, 1}
          ],
          do: {~c"en0", [flags: [:up], addr: ip]}

    assert LokiHub.Discovery.endpoints({:ok, ips}, 4780) == [
             %{kind: "lan", url: "http://10.0.0.1:4780"},
             %{kind: "lan", url: "http://172.16.0.1:4780"},
             %{kind: "lan", url: "http://172.31.0.1:4780"},
             %{kind: "tailscale", url: "http://100.64.0.1:4780"},
             %{kind: "tailscale", url: "http://100.127.255.254:4780"}
           ]
  end

  test "remote clients can only claim, with bounded attempts" do
    remote = %{build_conn() | remote_ip: {10, 0, 0, 9}}
    assert json_response(post(remote, "/api/pair/start", host()), 401)
    assert json_response(get(remote, "/api/homelab/info"), 401)

    for _ <- 1..20,
        do: assert(json_response(post(remote, "/api/pair/claim", peer("invalid")), 401))

    assert json_response(post(remote, "/api/pair/claim", peer("invalid")), 429)
  end

  test "a Mac in another session cannot receive a phone request" do
    {:ok, h} = Pairing.start(host())
    {:ok, other} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    join_lab(other)
    phone = join_lab(d)
    ref = push(phone, "jobs.control", %{"action" => "start"})
    assert_reply(ref, :error, %{reason: "offline"})
    assert {:error, :unauthorized} = Pairing.revoke(d.device_token, "mac")
  end

  test "chat, control, snapshots, events and role isolation" do
    {:ok, h} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    phone = join_lab(d)
    chat = %{"request_id" => "r", "text" => "hi"}
    ref = push(phone, "chat.send", chat)
    assert_reply(ref, :error, %{reason: "offline"})
    mac = join_lab(h)
    metadata = %{"bot_name" => "Loki", "preview" => "Hi"}
    image = %{"name" => "shot.png", "mime" => "image/png", "data_base64" => "YWJj"}
    media = Map.merge(chat, %{"text" => "", "attachments" => [image]})

    for items <- [
          [],
          nil,
          List.duplicate(image, 5),
          [%{image | "mime" => "application/pdf"}],
          [%{image | "name" => "../shot.png"}],
          [%{image | "data_base64" => "!"}],
          List.duplicate(%{image | "data_base64" => String.duplicate("A", 1_250_004)}, 2)
        ] do
      ref = push(phone, "chat.send", %{media | "attachments" => items})
      assert_reply(ref, :error)
    end

    for {src, event, p} <- [
          {phone, "chat.send", chat},
          {phone, "chat.send", media},
          {mac, "history.update", metadata},
          {mac, "chat.final", Map.merge(chat, metadata)},
          {phone, "sync.request", %{}},
          {mac, "bots.snapshot", %{"bots" => [%{"thread_id" => "t"}]}},
          {mac, "history.snapshot", %{"thread_id" => "t", "messages" => [], "last" => true}},
          {mac, "history.update", %{"thread_id" => "t", "removed" => ["gone"]}},
          {mac, "chat.failed", %{"request_id" => "r", "thread_id" => "t"}},
          {mac, "chat.delta", chat},
          {mac, "chat.final", chat},
          {mac, "jobs.snapshot", %{"jobs" => []}},
          {mac, "jobs.event", %{"status" => "done"}},
          {phone, "jobs.control", %{"action" => "pause", "job_id" => "j"}}
        ] do
      ref = push(src, event, p)
      assert_reply(ref, :ok)
      assert_push(^event, ^p)
    end

    {:ok, invite} = Pairing.invite(h.device_token)
    {:ok, another} = Pairing.claim(Map.put(peer(invite.pair_code), "device_id", "second"))
    join_lab(another)
    assert_push("jobs.snapshot", %{"jobs" => []})

    for {src, event, p} <- [
          {phone, "jobs.event", %{}},
          {mac, "sync.request", %{}},
          {phone, "history.snapshot", %{}},
          {phone, "history.update", %{}},
          {phone, "bots.snapshot", %{}},
          {phone, "chat.send", Map.put(chat, "local", 1)},
          {phone, "jobs.control", %{"action" => "cancel", "thread_id" => 123}},
          {mac, "chat.send", chat},
          {phone, "jobs.control", %{"action" => "bad"}}
        ] do
      ref = push(src, event, p)
      assert_reply(ref, :error)
    end
  end
end
