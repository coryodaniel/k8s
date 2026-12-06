[
  # mint_web_socket 1.0.6: Dialyzer infers that Mint.WebSocket.new/4 can never
  # return {:ok, conn, websocket}, so the success path of the websocket upgrade
  # in HTTPAdapter is reported as unreachable. It works at runtime.
  {"lib/k8s/client/mint/http_adapter.ex", :pattern_match},
  {"lib/k8s/client/mint/http_adapter.ex", :no_return},
  {"lib/k8s/client/mint/http_adapter.ex", :improper_list_constr}
]
