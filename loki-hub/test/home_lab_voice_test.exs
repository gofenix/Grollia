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
    relay(m, "voice.state", %{"phase" => "thinking"})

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
    assert_reply(ref, :ok, %{ignored: true})
    refute_push("voice.stop", _)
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

  test "no prebuffer is valid and late frames are acknowledged without forwarding", %{
    mac: m,
    phone: p
  } do
    relay(p, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})

    for fields <- [%{}, %{"pre_buffer_base64" => ""}, %{"pre_buffer_base64" => nil}] do
      relay(p, "voice.barge_in", Map.put(fields, "audio_end_ms", 0))
    end

    ref = push(p, "voice.stop", %{"voice_session_id" => "stale"})
    assert_reply(ref, :error, %{reason: "invalid_session"})
    relay(m, "voice.state", %{"phase" => "ended"})

    for {event, fields} <- [
          {"voice.stop", %{}},
          {"voice.audio", %{"pcm16_base64" => "AAA=", "sample_rate" => 16000}},
          {"voice.barge_in", %{"audio_end_ms" => 12}}
        ] do
      ref = push(p, event, Map.put(fields, "voice_session_id", "call"))
      assert_reply(ref, :ok, %{ignored: true})
      refute_push(^event, _)
    end
  end

  defp rpc(socket, event, payload) do
    ref = push(socket, event, payload)
    assert_reply(ref, :ok)
    assert_push(^event, ^payload)
  end

  @chunk %{"request_id" => "dict-1", "sample_rate" => 16000, "pcm16_base64" => "AAE=", "seq" => 0}
  @commit %{"request_id" => "dict-1", "sample_rate" => 16000}
  @cancel %{"request_id" => "dict-1"}
  @result %{"request_id" => "dict-1", "text" => "你好"}

  test "dictation is private and works with or without a call", %{host: h, mac: m, phone: p} do
    {:ok, invite} = Pairing.invite(h.device_token)
    {:ok, second} = Pairing.claim(Map.put(peer(invite.pair_code), "device_id", "second"))
    other = join_lab(second)
    rpc(p, "voice.transcribe_chunk", @chunk)
    ref = push(other, "voice.transcribe_cancel", @cancel)
    assert_reply(ref, :error, %{reason: "busy"})
    rpc(p, "voice.transcribe_commit", @commit)
    rpc(m, "voice.transcript", @result)
    refute_push("voice.transcript", _)

    relay(other, "voice.start", %{"thread_id" => "bot", "sample_rate" => 16000})
    rpc(p, "voice.transcribe_chunk", @chunk)
    rpc(p, "voice.transcribe_cancel", @cancel)
    ref = push(m, "voice.transcript", @result)
    assert_reply(ref, :ok, %{ignored: true})
    refute_push("voice.transcript", _)
    rpc(p, "voice.transcribe_chunk", %{@chunk | "seq" => 120})
    rpc(p, "voice.transcribe_commit", @commit)
    rpc(m, "voice.transcript", Map.merge(@result, %{"text" => "", "error" => "unavailable"}))
    relay(m, "voice.state", %{"phase" => "listening"})
  end

  test "dictation enforces direction, exact fields, limits and PCM16", %{phone: p, mac: m} do
    for patch <- [
          %{"sample_rate" => 24000},
          %{"seq" => -1},
          %{"seq" => 121},
          %{"seq" => 0.0},
          %{"request_id" => "bad id"},
          %{"request_id" => String.duplicate("x", 129)},
          %{"pcm16_base64" => ""},
          %{"pcm16_base64" => "AA=="},
          %{"pcm16_base64" => "bad!"},
          %{"pcm16_base64" => String.duplicate("A", 65540)},
          %{"voice_session_id" => "call"}
        ] do
      ref = push(p, "voice.transcribe_chunk", Map.merge(@chunk, patch))
      assert_reply(ref, :error, %{reason: "invalid_request"})
    end

    for {socket, event, payload} <- [
          {m, "voice.transcribe_chunk", @chunk},
          {m, "voice.transcribe_commit", @commit},
          {m, "voice.transcribe_cancel", @cancel},
          {p, "voice.transcript", @result},
          {p, "voice.transcribe_commit", @cancel},
          {p, "voice.transcribe_cancel", @commit},
          {p, "voice.transcribe_commit", %{@commit | "sample_rate" => 8000}},
          {m, "voice.transcript", %{@result | "text" => String.duplicate("x", 65537)}},
          {m, "voice.transcript", Map.put(@result, "error", "bad")},
          {m, "voice.transcript",
           Map.merge(@cancel, %{"text" => "", "error" => String.duplicate("x", 257)})}
        ] do
      ref = push(socket, event, payload)
      assert_reply(ref, :error, %{reason: "invalid_request"})
    end
  end
end
