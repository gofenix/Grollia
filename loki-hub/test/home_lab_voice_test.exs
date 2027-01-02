defmodule LokiHub.HomeLabVoiceTest do
  use ExUnit.Case
  import Phoenix.ChannelTest
  import HubFixtures
  alias LokiHub.Pairing
  @endpoint LokiHubWeb.Endpoint

  defp join_lab(d) do
    {:ok, s} = connect(LokiHubWeb.UserSocket, %{"token" => d.device_token})
    {:ok, _, s} = subscribe_and_join(s, "homelab:main", %{})
    s
  end

  setup do
    {:ok, h} = Pairing.start(host())
    {:ok, d} = Pairing.claim(peer(h.pair_code))
    %{host: h, mac: join_lab(h), phone: join_lab(d)}
  end

  defp relay(socket, event, fields) do
    payload = Map.put(fields, "voice_session_id", "call")
    ref = push(socket, event, payload)
    assert_reply(ref, :ok)
    assert_push(^event, ^payload)
  end

  test "ordered two-way call", %{mac: m, phone: p} do
    relay(p, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})
    relay(m, "voice.state", %{"phase" => "listening"})
    relay(p, "voice.audio", %{"pcm16_base64" => "AAA=", "sample_rate" => 16000})
    relay(m, "voice.caption", %{"role" => "user", "text" => "hi", "final" => true})

    relay(m, "voice.agent_audio", %{
      "sample_rate" => 24000,
      "generation" => 0,
      "pcm16_base64" => "AAA="
    })

    relay(p, "voice.barge_in", %{
      "item_id" => "item",
      "audio_end_ms" => 42,
      "pre_buffer_base64" => "AAA="
    })

    relay(p, "voice.stop", %{})
  end

  test "a second paired phone cannot hijack or receive the call", %{host: h, phone: p, mac: m} do
    {:ok, invite} = Pairing.invite(h.device_token)
    {:ok, second} = Pairing.claim(Map.put(peer(invite.pair_code), "device_id", "second"))
    other = join_lab(second)
    relay(p, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})

    ref =
      push(other, "voice.start", %{
        "voice_session_id" => "other",
        "thread_id" => "bot",
        "sample_rate" => 16000
      })

    assert_reply(ref, :error, %{reason: "busy"})
    ref = push(other, "voice.stop", %{"voice_session_id" => "call"})
    assert_reply(ref, :error, %{reason: "invalid_session"})
    relay(m, "voice.caption", %{"role" => "agent", "text" => "private", "final" => true})
    refute_push("voice.caption", _)
    relay(m, "voice.state", %{"phase" => "ended"})
    relay(other, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})
  end

  test "disconnect stops the Mac backend", %{phone: p} do
    relay(p, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})
    Process.unlink(p.channel_pid)
    close(p)
    assert_push("voice.stop", %{"voice_session_id" => "call"})
  end

  test "reject invalid frames and direction", %{phone: p, mac: m} do
    relay(p, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})

    for data <- ["ABC!", "AA==", "", String.duplicate("A", 65540)] do
      ref =
        push(p, "voice.audio", %{
          "voice_session_id" => "call",
          "sample_rate" => 16000,
          "pcm16_base64" => data
        })

      assert_reply(ref, :error, %{reason: "invalid_request"})
    end

    for {socket, event, fields} <- [
          {m, "voice.stop", %{}},
          {p, "voice.state", %{"phase" => "held"}},
          {p, "voice.stop", %{"voice_session_id" => " "}},
          {p, "voice.barge_in", %{"audio_end_ms" => -1}},
          {m, "voice.caption", %{"role" => "agent", "final" => 1, "text" => "hi"}}
        ] do
      ref = push(socket, event, Map.put_new(fields, "voice_session_id", "call"))
      assert_reply(ref, :error, %{reason: "invalid_request"})
    end
  end
end
