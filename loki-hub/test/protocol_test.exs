defmodule LokiHub.ProtocolTest do
  use ExUnit.Case, async: true
  alias LokiHub.Protocol

  for path <- Path.wildcard(Path.expand("../../protocol/fixtures/*.json", __DIR__)) do
    name = Path.basename(path, ".json")

    test name do
      result = Protocol.validate(HubFixtures.fixture(unquote(name)))

      if String.starts_with?(unquote(name), "invalid_"),
        do: assert(match?({:error, _}, result)),
        else: assert(result == :ok)
    end
  end

  test "invalid envelope and event substitution" do
    p = HubFixtures.fixture("device_command_click")

    for bad <- [
          nil,
          [],
          Map.delete(p, "message_id"),
          %{p | "type" => "unknown"},
          %{p | "generation" => -1}
        ] do
      assert {:error, _} = Protocol.validate(bad)
    end

    assert {:error, _} = Protocol.validate("lease.acquire", p)
  end
end
