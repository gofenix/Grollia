ExUnit.start(assert_receive_timeout: 1000)

test_state = Application.fetch_env!(:loki_hub, :state_path)

ExUnit.after_suite(fn _ ->
  File.rm(test_state)
  File.rmdir(Path.dirname(test_state))
end)

defmodule HubFixtures do
  def host,
    do: %{"host_device_id" => "mac", "host_device_name" => "Mac", "device_kind" => "mac_desktop"}

  def peer(c),
    do: %{
      "pair_code" => c,
      "device_id" => "android",
      "device_name" => "Phone",
      "device_kind" => "android_phone"
    }

  def fixture(name),
    do:
      File.read!(Path.expand("../../protocol/fixtures/#{name}.json", __DIR__)) |> Jason.decode!()
end
