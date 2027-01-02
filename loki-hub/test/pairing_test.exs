defmodule LokiHub.PairingTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Plug.Conn
  import HubFixtures
  alias LokiHub.Pairing
  @endpoint LokiHubWeb.Endpoint
  defp auth(t), do: put_req_header(build_conn(), "authorization", "Bearer " <> t)

  test "HTTP pairing, listing, one-time claim and revoke" do
    assert json_response(get(build_conn(), "/healthz"), 200) == %{"ok" => true, "version" => "1"}
    h = json_response(post(build_conn(), "/api/pair/start", host()), 200)
    assert h["hub_ws_url"] == "ws://www.example.com/socket/websocket"
    assert {:ok, _, _} = DateTime.from_iso8601(h["expires_at"])
    assert h["pair_token"] != h["device_token"]
    p = peer(h["pair_code"])
    d = json_response(post(build_conn(), "/api/pair/claim", p), 200)
    assert d["session_id"] == h["session_id"]
    assert d["paired_with"]["device_id"] == "mac"
    assert json_response(post(build_conn(), "/api/pair/claim", p), 401)

    assert %{"devices" => [_, _]} =
             json_response(get(auth(d["device_token"]), "/api/devices"), 200)

    assert %{"revoked" => true} =
             json_response(
               post(auth(h["device_token"]), "/api/pair/revoke", %{"device_id" => "android"}),
               200
             )

    assert json_response(get(auth(d["device_token"]), "/api/devices"), 401)
    assert json_response(get(build_conn(), "/api/devices"), 401)
  end

  test "invalid device, expired code, host revocation, collision and concurrent claims" do
    assert json_response(post(build_conn(), "/api/pair/start", %{"device_kind" => "x"}), 400)
    {:ok, h} = Pairing.start(host(), 0)
    assert {:error, :unauthorized} = Pairing.claim(peer(h.pair_code))
    {:ok, h} = Pairing.start(host())
    assert {:ok, _} = Pairing.revoke(h.device_token, "mac")
    assert {:error, :unauthorized} = Pairing.claim(peer(h.pair_code))
    {:ok, h} = Pairing.start(host())

    assert {:error, :invalid_device} =
             Pairing.claim(Map.put(peer(h.pair_code), "device_id", "mac"))

    results =
      Task.async_stream(1..12, fn _ -> Pairing.claim(peer(h.pair_code)) end) |> Enum.to_list()

    assert Enum.count(results, &match?({:ok, {:ok, _}}, &1)) == 1
  end
end
