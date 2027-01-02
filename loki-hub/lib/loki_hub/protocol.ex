defmodule LokiHub.Protocol do
  @moduledoc "Validates v1 against the subset of JSON Schema used by the shared contract."
  @external_resource Path.expand("../../../protocol/v1/schema.json", __DIR__)
  @schema File.read!(@external_resource) |> Jason.decode!()
  @events Map.new(@schema["oneOf"], fn spec -> {spec["properties"]["type"]["const"], spec} end)
  @base Map.delete(@schema, "oneOf")
  def validate(p) when is_map(p) do
    spec = @events[p["type"]]
    if spec && valid?(@base, p) && valid?(spec, p), do: :ok, else: {:error, :invalid_payload}
  end

  def validate(_), do: {:error, :invalid_payload}
  def validate(event, %{"type" => event} = p) when event != "lease.granted", do: validate(p)
  def validate(_, _), do: {:error, :invalid_event}
  defp valid?(%{"const" => c}, v), do: c === v
  defp valid?(%{"enum" => values}, v), do: v in values

  defp valid?(%{"oneOf" => variants} = s, v) do
    valid?(Map.delete(s, "oneOf"), v) and Enum.count(variants, &valid?(&1, v)) == 1
  end

  defp valid?(%{"type" => "object"} = s, v) do
    is_map(v) and Enum.all?(Map.get(s, "required", []), &Map.has_key?(v, &1)) and
      Enum.all?(Map.get(s, "properties", %{}), fn {k, sub} ->
        not Map.has_key?(v, k) or valid?(sub, v[k])
      end)
  end

  defp valid?(%{"type" => "array"} = s, v),
    do: is_list(v) and (not Map.has_key?(s, "items") or Enum.all?(v, &valid?(s["items"], &1)))

  defp valid?(%{"type" => "string"} = s, v),
    do: is_binary(v) and byte_size(v) >= Map.get(s, "minLength", 0)

  defp valid?(%{"type" => "integer", "minimum" => min}, v), do: is_integer(v) and v >= min
  defp valid?(%{"type" => "integer"}, v), do: is_integer(v)
  defp valid?(%{"type" => "boolean"}, v), do: is_boolean(v)
  defp valid?(%{"type" => "number"}, v), do: is_number(v)
  defp valid?(_, _), do: false
end
