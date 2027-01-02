defmodule LokiHubWeb.Router do
  use Phoenix.Router

  scope "/", LokiHubWeb do
    get("/api/homelab/info", PairController, :info)
    get("/healthz", PairController, :health)
    post("/api/pair/start", PairController, :start)
    post("/api/pair/claim", PairController, :claim)
    post("/api/pair/revoke", PairController, :revoke)
    get("/api/devices", PairController, :devices)
  end
end
