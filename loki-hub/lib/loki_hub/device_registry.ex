defmodule LokiHub.DeviceRegistry do
  use GenServer
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  # OTP 28 priority aliases put preemption ahead of queued ordinary channel pushes.
  def register(s, id) do
    {:ok, _} = Registry.register(LokiHub.Registry, {s, id, self()}, :erlang.alias([:priority]))
  end

  def current?(s, id, pid), do: Registry.lookup(LokiHub.Registry, {s, id, pid}) != []

  def preempt(s, id, pid, payload) do
    case Registry.lookup(LokiHub.Registry, {s, id, pid}) do
      [{^pid, address}] -> :erlang.send(address, {:event, payload}, [:priority])
      [] -> :ok
    end
  end

  def init(state), do: {:ok, state}
  def get(s, id), do: GenServer.call(__MODULE__, {:get, {s, id}})
  def put(s, id, info), do: GenServer.call(__MODULE__, {:put, {s, id}, info})

  def handle_call({:get, key}, _, state),
    do:
      {:reply,
       Map.get(state, key, %{pid: nil, connection_epoch: nil, capabilities: nil, display: nil}),
       state}

  def handle_call({:put, key, info}, _, state), do: {:reply, :ok, Map.put(state, key, info)}
end
