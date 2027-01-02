defmodule LokiHubWeb.PairController do
  use Phoenix.Controller, formats: [:json]
  alias LokiHub.{Pairing, DuplexSession}
  def health(conn, _), do: json(conn, %{ok: true, version: "1"})
  def info(%{remote_ip: {127, _, _, _}} = conn, _), do: json(conn, LokiHub.Discovery.info())
  def info(conn, _), do: respond(conn, {:error, :unauthorized})

  def start(%{remote_ip: {127, _, _, _}} = conn, _),
    do:
      respond(
        conn,
        if(t = token(conn), do: Pairing.invite(t), else: Pairing.start(conn.body_params))
      )

  def start(conn, _), do: respond(conn, {:error, :unauthorized})
  def claim(conn, _), do: respond(conn, Pairing.claim(conn.body_params, conn.remote_ip))

  def revoke(conn, _),
    do: respond(conn, Pairing.revoke(token(conn), conn.body_params["device_id"]))

  def devices(conn, _) do
    case Pairing.authenticate(token(conn)) do
      {:ok, d} -> json(conn, %{devices: DuplexSession.devices(d.session_id)})
      err -> respond(conn, err)
    end
  end

  defp token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> token
      _ -> nil
    end
  end

  defp respond(conn, {:ok, %{device_token: _} = data}) do
    url =
      Plug.Conn.request_url(conn)
      |> URI.parse()
      |> Map.merge(%{
        scheme: if(conn.scheme == :https, do: "wss", else: "ws"),
        path: "/socket/websocket",
        query: nil
      })
      |> URI.to_string()

    json(conn, Map.put(data, :hub_ws_url, url))
  end

  defp respond(conn, {:ok, data}), do: json(conn, data)

  defp respond(conn, {:error, :rate_limited}),
    do: conn |> put_status(429) |> json(%{error: :rate_limited})

  defp respond(conn, {:error, reason}),
    do:
      conn
      |> put_status(if(reason == :unauthorized, do: 401, else: 400))
      |> json(%{error: reason})
end
