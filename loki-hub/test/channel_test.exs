defmodule LokiHub.ChannelTest do
  use ExUnit.Case
  import Phoenix.ChannelTest
  import HubFixtures
  alias LokiHub.{Pairing, DuplexSession}
  alias LokiHubWeb.UserSocket
  @endpoint LokiHubWeb.Endpoint
  setup do
    {:ok, h} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    %{h: h, d: d, mac: join_device(h, "mac"), android: join_device(d, "android")}
  end

  defp join_device(d, id, epoch \\ 1) do
    {:ok, s} = connect(UserSocket, %{"token" => d.device_token})
    {:ok, _, s} = subscribe_and_join(s, "device:session:" <> d.session_id, %{})
    hello = fixture("device_hello_" <> id) |> Map.put("connection_epoch", epoch)
    assert %{} = event(s, hello)
    s
  end

  defp event(s, p, status \\ :ok) do
    d = s.assigns.device

    payload =
      Map.merge(%{"v" => 1, "message_id" => Pairing.id(), "source_device_id" => d.device_id}, p)
      |> Map.put("session_id", d.session_id)

    ref = push(s, p["type"], payload)
    assert_reply(ref, ^status, result)
    result
  end

  defp acquire(s, target, status \\ :ok),
    do: event(s, %{"type" => "lease.acquire", "device_id" => target}, status)

  test "joining peers each see the other hello" do
    assert_push("device.hello", %{"source_device_id" => "mac"})
    assert_push("device.hello", %{"source_device_id" => "android"})
  end

  for {from, to} <- [mac: :android, android: :mac] do
    test "#{from} controls #{to}", ctx do
      a = ctx[unquote(from)]
      b = ctx[unquote(to)]
      src = a.assigns.device.device_id
      dst = b.assigns.device.device_id
      request = %{"type" => "observation.request", "device_id" => dst}
      event(a, request)
      assert_push("observation.request", %{"source_device_id" => ^src, "device_id" => ^dst})

      for type <- ["observation.snapshot", "observation.delta"] do
        p =
          fixture(String.replace(type, ".", "_"))
          |> Map.merge(%{"source_device_id" => dst, "device_id" => src})

        event(b, p)
        assert_push(^type, %{"source_device_id" => ^dst})
      end

      grant = acquire(a, dst)
      assert_push("lease.granted", ^grant)
      assert_push("lease.granted", ^grant)

      cmd =
        fixture("device_command_click")
        |> Map.merge(%{
          "generation" => 999,
          "lease_id" => grant["lease_id"],
          "source_device_id" => src,
          "device_id" => dst
        })

      event(a, cmd)
      assert_push("device.command", %{"generation" => 999, "device_id" => ^dst})

      receipt =
        fixture("action_receipt_stale_generation")
        |> Map.merge(%{"source_device_id" => dst, "device_id" => src})

      event(b, receipt)
      assert_push("action.receipt", %{"status" => "stale_generation"})
      assert DuplexSession.receipt(ctx.h.session_id, "click")["status"] == "stale_generation"
      event(a, %{"type" => "lease.release", "device_id" => dst, "lease_id" => grant["lease_id"]})
      assert_push("lease.release", %{"device_id" => ^dst})
      assert %{reason: "invalid_lease"} = event(a, cmd, :error)
    end
  end

  test "addressed observations and receipts only reach the requester", ctx do
    {:ok, invitation} = Pairing.invite(ctx.h.device_token)
    {:ok, other} = Pairing.claim(Map.put(peer(invitation.pair_code), "device_id", "other"))
    {:ok, s} = connect(UserSocket, %{"token" => other.device_token})
    {:ok, _, third} = subscribe_and_join(s, "device:session:" <> other.session_id, %{})

    hello =
      Map.merge(fixture("device_hello_android"), %{
        "source_device_id" => "other",
        "device_id" => "other"
      })

    event(third, hello)

    for fixture_name <- [
          "observation_snapshot",
          "observation_delta",
          "action_receipt_stale_generation"
        ] do
      payload =
        Map.merge(fixture(fixture_name), %{"source_device_id" => "mac", "device_id" => "android"})

      type = payload["type"]
      event(ctx.mac, payload)
      assert_push(^type, %{"device_id" => "android"})
      refute_push(^type, _, 50)
    end
  end

  test "lease conflict, capabilities, soft hold and takeover", ctx do
    grant = acquire(ctx.mac, "android")
    assert %{reason: "lease_conflict"} = acquire(ctx.android, "android", :error)

    event(ctx.android, %{
      "type" => "device.capabilities_changed",
      "device_id" => "android",
      "capabilities" => %{"actions" => []}
    })

    assert_push("device.capabilities_changed", _)
    p = fixture("device_preempt_human_takeover")
    event(ctx.android, %{p | "reason" => "voice_soft_hold"})
    d = Enum.find(DuplexSession.devices(ctx.h.session_id), &(&1.device_id == "android"))
    assert d.active_lease.lease_id == grant["lease_id"]
    assert d.capabilities == %{"actions" => []}
    event(ctx.android, p)
    assert_push("device.preempt", %{"reason" => "human_takeover"})

    assert %{reason: "invalid_lease"} =
             event(
               ctx.mac,
               Map.put(fixture("device_command_click"), "lease_id", grant["lease_id"]),
               :error
             )
  end

  test "replacement epoch survives stale termination", ctx do
    acquire(ctx.mac, "android")
    acquire(ctx.android, "mac")
    replacement = join_device(ctx.d, "android", 2)
    assert_push("device.preempt", %{"reason" => "connection_lost"})
    assert Enum.all?(DuplexSession.devices(ctx.h.session_id), &is_nil(&1.active_lease))
    grant = acquire(ctx.mac, "android")
    DuplexSession.disconnect(ctx.h.session_id, "android")

    assert %{reason: "stale_epoch"} =
             event(
               replacement,
               %{"type" => "lease.acquire", "device_id" => "mac", "connection_epoch" => 1},
               :error
             )

    assert Enum.any?(
             DuplexSession.devices(ctx.h.session_id),
             &((&1.online and &1.active_lease) && &1.active_lease.lease_id == grant["lease_id"])
           )
  end

  test "channel termination preempts and releases both leases", ctx do
    acquire(ctx.mac, "android")
    acquire(ctx.android, "mac")
    Process.unlink(ctx.android.channel_pid)
    close(ctx.android)
    assert_push("device.preempt", %{"device_id" => "android", "reason" => "connection_lost"})
    assert Enum.all?(DuplexSession.devices(ctx.h.session_id), &is_nil(&1.active_lease))
    assert %{reason: "offline"} = acquire(ctx.mac, "android", :error)
  end

  test "spoof, cross-session join, unknown and revoked tokens", ctx do
    assert :error = connect(UserSocket, %{"token" => "bogus"})
    {:ok, s} = connect(UserSocket, %{"token" => ctx.d.device_token})
    assert {:error, _} = subscribe_and_join(s, "device:session:other", %{})

    assert %{reason: "unauthorized"} =
             event(ctx.mac, fixture("device_preempt_human_takeover"), :error)

    ref = Process.monitor(ctx.android.channel_pid)
    assert {:ok, _} = Pairing.revoke(ctx.h.device_token, "android")
    assert_receive {:DOWN, ^ref, _, _, _}
    assert_push("device.preempt", %{"reason" => "connection_lost"})
    assert :error = connect(UserSocket, %{"token" => ctx.d.device_token})
  end

  test "preemption overtakes ordinary pushes queued on a busy peer", ctx do
    pid = ctx.mac.channel_pid
    :sys.suspend(pid)

    try do
      event(ctx.android, fixture("observation_snapshot"))
      event(ctx.android, fixture("device_preempt_human_takeover"))
    after
      :sys.resume(pid)
    end

    assert_receive %Phoenix.Socket.Message{event: event}
                   when event in ["device.preempt", "observation.snapshot"]

    assert event == "device.preempt"
    assert_push("observation.snapshot", _)
  end

  test "unauthorized holder cannot borrow an active lease", ctx do
    grant = acquire(ctx.mac, "android")

    cmd =
      Map.merge(fixture("device_command_click"), %{
        "lease_id" => grant["lease_id"],
        "source_device_id" => "android"
      })

    assert %{reason: "invalid_lease"} = event(ctx.android, cmd, :error)
  end

  test "expiry fires even without traffic", ctx do
    Application.put_env(:loki_hub, :lease_ms, 20)
    on_exit(fn -> Application.delete_env(:loki_hub, :lease_ms) end)
    acquire(ctx.mac, "android")
    assert_push("device.preempt", %{"reason" => "lease_expired"})
  end
end
