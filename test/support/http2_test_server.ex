defmodule K8s.Test.HTTP2TestServer do
  @moduledoc """
  A plug served by Bandit over TLS with only HTTP/2 enabled, to exercise
  `K8s.Client.MintHTTPProvider` on a connection shared by all requests.

  The request path selects what the server does:

    * `/respond` - answers `200` with a JSON body
    * `/silent` - never answers
    * `/reset` - starts a response, then resets the stream

  `/silent` and `/reset` first send `{:request, path}` to the process given
  as the plug's option, so a test knows the request has arrived.
  """

  @behaviour Plug

  import Plug.Conn

  @doc """
  The options to start `Bandit` with, on a free local port. `notify` receives
  a message for every request that will not be answered.
  """
  @spec options(pid()) :: keyword()
  def options(notify) do
    [
      plug: {__MODULE__, notify},
      scheme: :https,
      port: 0,
      ip: :loopback,
      startup_log: false,
      http_1_options: [enabled: false],
      thousand_island_options: [transport_options: K8s.Test.TLSTestServer.identity()]
    ]
  end

  @doc """
  The port a started server listens on.
  """
  @spec port(pid()) :: :inet.port_number()
  def port(server) do
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end

  @impl Plug
  def init(notify), do: notify

  @impl Plug
  def call(%Plug.Conn{request_path: "/respond"} = conn, _notify) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, ~s({"ok":"true"}))
  end

  def call(%Plug.Conn{request_path: "/silent"} = conn, notify) do
    send(notify, {:request, "/silent"})
    Process.sleep(:infinity)
    conn
  end

  def call(%Plug.Conn{request_path: "/reset"} = conn, notify) do
    send(notify, {:request, "/reset"})

    {:ok, conn} =
      conn
      |> put_resp_content_type("application/json")
      |> send_chunked(200)
      |> chunk(~s({"ok":))

    reset_stream(conn)
    Process.sleep(:infinity)
    conn
  end

  # Bandit has no public way to reset a stream from a plug. This asks its
  # connection process to send RST_STREAM (INTERNAL_ERROR) for this request,
  # the way Bandit's own stream process does.
  @spec reset_stream(Plug.Conn.t()) :: term()
  defp reset_stream(%Plug.Conn{adapter: {Bandit.Adapter, adapter}}) do
    stream = adapter.transport
    send(stream.connection_pid, {{:send_rst_stream, 2}, stream.stream_id})
  end
end
