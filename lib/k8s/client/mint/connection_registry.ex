defmodule K8s.Client.Mint.ConnectionRegistry do
  @moduledoc """
  A registry for open connections. As HTTP/2 allows simultaneous requests,
  we handle multiple requests with one process. In this case, the registry
  stores the PID of the HTTPAdapter which is connected according to the
  given connection details (URI/opts).

  HTTP/1 only allows one request per connection at a time. In order to
  support simultaneous requests, we need a connection pool. This is where
  the `:poolboy` library comes in.

  ## The life of a connection

  Every connection this registry has opened is in exactly one of two tables
  until its process stops:

    * **current** - the one connection (or pool) new requests to a server
      are given. At most one per connection details.
    * **retiring** - connections that were stood down: found to no longer
      take requests while they were current. A retiring connection is given
      no new requests. It finishes the requests it carries, watches
      included, and then closes itself.

  A connection moves from current to retiring and never back. Both the move
  and the forgetting of a stopped connection go by the connection's own
  process, not by the connection details: several connections to one server
  can be retiring at once, and a connection stops some time after another
  has become current for the same server.

  The constraints this relies on, the reasoning behind them and what is
  not covered are in `README.md` in this directory.
  """

  use GenServer

  alias K8s.Client.HTTPError
  alias K8s.Client.Mint.HTTPAdapter

  require Logger
  import K8s.Sys.Logger, only: [log_prefix: 1]

  @poolboy_config [
    worker_module: K8s.Client.Mint.HTTPAdapter,
    size: 10,
    max_overflow: 20,
    strategy: :fifo
  ]

  @type uriopts :: {URI.t(), keyword()}
  @type adapter_type_t :: :adapter_pool | :singleton
  @type adapter_pool_t :: %{required(:adapter) => pid(), required(:pool) => pid() | nil}

  @typedoc """
  The registry's tables.

  - `:current` - The connection (or pool) new requests are given, by connection details.
  - `:retiring` - The connections that were stood down, each with the details it served.
  """
  @type t :: %__MODULE__{
          current: %{HTTPAdapter.connection_args_t() => {adapter_type_t(), pid()}},
          retiring: %{pid() => HTTPAdapter.connection_args_t()}
        }

  defstruct current: %{}, retiring: %{}

  @doc """
  Starts the registry.
  """
  @spec start_link(any) :: GenServer.on_start()
  def start_link(_) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @doc """
  ets a `HTTPAdapter` process from the registry.

  If the returned process is an adapter pool, an adapter is checked out from
  the pool and a map with both PIDs is returned.

  If the returned process is an adapter process, a map with its PID and `pool`
  set to `nil` is returned.
  """
  @spec checkout(uriopts()) :: {:ok, adapter_pool_t()} | {:error, HTTPError.t()}
  def checkout({uri, opts}) do
    key = HTTPAdapter.connection_args(uri, opts)

    case GenServer.call(__MODULE__, {:get_or_open, key}, :infinity) do
      {:ok, {:singleton, pid}} ->
        # Check if the connection is open for writing.
        if HTTPAdapter.open?(pid, :write) do
          {:ok, %{adapter: pid, pool: nil}}
        else
          # The connection does not take requests anymore. It is stood down
          # and the next attempt opens another.
          Logger.debug(
            log_prefix("Connection is not open for writing. Standing it down."),
            library: :k8s
          )

          stand_down(key, pid)
          checkout({uri, opts})
        end

      {:ok, {:adapter_pool, pool_pid}} ->
        try do
          {:ok, %{adapter: :poolboy.checkout(pool_pid), pool: pool_pid}}
        catch
          :exit, {:timeout, _} ->
            {:error,
             HTTPError.new(message: "Failed getting a connection. The connection pool is empty")}

          :exit, reason ->
            {:error,
             HTTPError.new(
               message: "Failed getting a connection. The connection pool has stopped",
               adapter_specific_error: reason
             )}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Stands the connection `pid` down if it is the current one for `key`: it
  becomes retiring and is told to close once it carries no requests. Does
  nothing for a connection that is not current, so it is safe to call late
  or more than once.
  """
  @spec stand_down(HTTPAdapter.connection_args_t(), pid()) :: :ok
  def stand_down(key, pid) do
    GenServer.cast(__MODULE__, {:stand_down, key, pid})
  end

  @doc """
  Returns the registry's tables: the current and the retiring connections.
  """
  @spec connections() :: t()
  def connections do
    GenServer.call(__MODULE__, :connections)
  end

  @spec checkin(adapter_pool_t()) :: :ok
  def checkin(%{pool: nil}), do: :ok

  def checkin(%{adapter: worker_pid, pool: pool_pid}) do
    :poolboy.checkin(pool_pid, worker_pid)
  end

  @impl true
  def init(:ok) do
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:get_or_open, key}, _from, %__MODULE__{current: current} = state)
      when is_map_key(current, key) do
    {:reply, Map.fetch(current, key), state}
  end

  def handle_call({:get_or_open, key}, _from, state) do
    {scheme, host, port, opts} = key

    # Connect to the server to see if the server supports HTTP/2
    with {:ok, conn} <- Mint.HTTP.connect(scheme, host, port, opts),
         {type, adapter_spec} <- get_adapter_spec(conn, key),
         {:ok, adapter} <-
           DynamicSupervisor.start_child(K8s.Client.Mint.ConnectionSupervisor, adapter_spec) do
      Mint.HTTP.close(conn)
      Process.monitor(adapter)
      current = Map.put(state.current, key, {type, adapter})
      {:reply, {:ok, {type, adapter}}, struct!(state, current: current)}
    else
      {:error, %HTTPError{} = error} ->
        {:reply, {:error, error}, state}

      {:error, error} ->
        {:reply, {:error, HTTPError.from_exception(error)}, state}
    end
  end

  def handle_call(:connections, _from, state) do
    {:reply, state, state}
  end

  # The move from current to retiring. It is made only while `pid` is still
  # the current connection for `key`: by the time a caller's report arrives,
  # another caller's may have been handled and a replacement registered
  # under the same key.
  @impl true
  def handle_cast({:stand_down, key, pid}, state) do
    case state.current do
      %{^key => {_type, ^pid}} ->
        HTTPAdapter.drain(pid)

        {:noreply,
         struct!(state,
           current: Map.delete(state.current, key),
           retiring: Map.put(state.retiring, pid, key)
         )}

      _not_current ->
        {:noreply, state}
    end
  end

  # A stopped connection leaves the table it is in. It is looked up by its
  # process: a retiring connection stops after another has become current
  # for its key, and that one stays.
  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    Logger.debug(log_prefix("DOWN of process #{inspect(pid)} received."), library: :k8s)

    {:noreply,
     struct!(state,
       current: Map.reject(state.current, fn {_key, {_type, current}} -> current == pid end),
       retiring: Map.delete(state.retiring, pid)
     )}
  end

  def handle_info(other, state) do
    Logger.debug(log_prefix("other message received: #{inspect(other)}"), library: :k8s)
    {:noreply, state}
  end

  @spec get_adapter_spec(Mint.HTTP.t(), HTTPAdapter.connection_args_t()) ::
          {adapter_type_t(), :supervisor.child_spec()}
  defp get_adapter_spec(conn, conn_args) do
    case Mint.HTTP.protocol(conn) do
      :http1 ->
        {:adapter_pool,
         %{id: conn_args, start: {:poolboy, :start_link, [@poolboy_config, conn_args]}}}

      :http2 ->
        {:singleton, {HTTPAdapter, conn_args}}
    end
  end
end
