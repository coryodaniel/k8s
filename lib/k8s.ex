defmodule K8s do
  @moduledoc "Kubernetes API Client for Elixir"

  @doc false
  @spec http_provider() :: module()
  @deprecated "Call K8s.default_http_provider/0 instead"
  def http_provider, do: default_http_provider()

  @doc "Returns the default HTTP Provider"
  @spec default_http_provider() :: module()
  def default_http_provider do
    Application.get_env(:k8s, :http_provider, K8s.Client.MintHTTPProvider)
  end

  @doc """
  Returns the _default_ driver for discovery.

  Each `K8s.Conn` can have its own driver set. If unset, this value will be used.

  Defaults to `K8s.Discovery.Driver.HTTP`

  ## Example mix config
  In the example below `dev` and `test` clusters will use the File driver, while `prod` will use the HTTP driver.

  Cluster names can be atoms or strings, but are internally stored as strings.

  ```elixir
  use Mix.Config

  config :k8s,
    discovery_driver: K8s.Discovery.Driver.File,
    discovery_opts: [config: "test/support/discovery/example.json"]
  ```
  """
  @spec default_discovery_driver() :: module()
  def default_discovery_driver do
    Application.get_env(:k8s, :discovery_driver, K8s.Discovery.Driver.HTTP)
  end

  @doc """
  Returns default opts for the discovery driver. This is also configurable per `K8s.Conn`
  """
  @spec default_discovery_opts() :: Keyword.t()
  def default_discovery_opts do
    Application.get_env(:k8s, :discovery_opts, [])
  end

  @doc """
  Returns the default CAStore
  """
  @spec default_cacertfile() :: module()
  def default_cacertfile do
    Application.get_env(:k8s, :cacertfile, CAStore.file_path())
  end

  @doc """
  Returns the time in milliseconds a connection to the cluster may take to
  open, or `nil` to leave the limit to the HTTP client (`Mint`: 30 seconds).

  ## Example mix config

  ```elixir
  config :k8s, connect_timeout: 3_000
  ```
  """
  @spec default_connect_timeout() :: pos_integer() | nil
  def default_connect_timeout do
    Application.get_env(:k8s, :connect_timeout)
  end

  @doc """
  Returns the time in milliseconds a request waits for the next part of its
  response before it is cancelled and an error returned. Defaults to
  `:infinity`.

  The limit applies to requests that read or write resources. Requests whose
  response is consumed as a stream (`K8s.Client.stream/3`, watches) are not
  limited by it. It can be set per request with the `:recv_timeout` HTTP
  option:

  ```elixir
  K8s.Client.run(conn, operation, recv_timeout: 5_000)
  ```

  ## Example mix config

  ```elixir
  config :k8s, recv_timeout: 10_000
  ```
  """
  @spec default_recv_timeout() :: timeout()
  def default_recv_timeout do
    Application.get_env(:k8s, :recv_timeout, :infinity)
  end

  @doc false
  @spec websocket_provider() :: module()
  def websocket_provider do
    Application.get_env(:k8s, :websocket_provider, K8s.Client.WebSocketProvider)
  end
end
