defmodule LokiHub.StateStore do
  @moduledoc "Atomic snapshots of pairing credentials. Live leases and unused codes never survive restart."
  defp path, do: Application.fetch_env!(:loki_hub, :state_path)

  def load do
    case File.read(path()) do
      {:error, :enoent} ->
        {LokiHub.Pairing.id(), []}

      {:ok, json} ->
        %{"version" => 1, "salt" => salt, "devices" => rows} = Jason.decode!(json)

        {salt,
         Enum.map(rows, fn row ->
           {row["digest"],
            %{
              session_id: row["session_id"],
              device_id: row["device_id"],
              device_kind: row["device_kind"],
              device_name: row["device_name"]
            }}
         end)}

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: path()
    end
  end

  def save(salt, devices) do
    file = path()
    File.mkdir_p!(Path.dirname(file))
    rows = Enum.map(devices, fn {key, d} -> Map.put(d, :digest, key) end)
    tmp = file <> "." <> LokiHub.Pairing.id()

    try do
      File.open!(tmp, [:write, :exclusive, :binary], fn io ->
        File.chmod!(tmp, 0o600)
        :ok = IO.binwrite(io, Jason.encode!(%{version: 1, salt: salt, devices: rows}))
        :ok = :file.sync(io)
      end)

      File.rename!(tmp, file)
    after
      File.rm(tmp)
    end
  end
end
