defmodule K8s.Test.TCPRelay do
  @moduledoc """
  Relays TCP connections to a local port, and can be told to stop passing
  bytes without closing anything. To the client the connection then looks
  the way a dead one does: open, and silent.
  """

  @doc """
  Starts a relay to `upstream_port` and returns it with the port it listens
  on. The relay is linked to the calling process.
  """
  @spec start(:inet.port_number()) :: {pid(), :inet.port_number()}
  def start(upstream_port) do
    parent = self()
    relay = spawn_link(fn -> init(upstream_port, parent) end)

    receive do
      {:listening, port} -> {relay, port}
    end
  end

  @doc """
  Stops passing bytes in both directions on every connection of the relay.
  """
  @spec go_silent(pid()) :: :ok
  def go_silent(relay) do
    send(relay, {:go_silent, self()})

    receive do
      :silent -> :ok
    end
  end

  @spec init(:inet.port_number(), pid()) :: no_return()
  defp init(upstream_port, parent) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    relay = self()
    spawn_link(fn -> accept(listen, upstream_port, relay) end)
    send(parent, {:listening, port})
    connections(listen, [])
  end

  # `listen` is held so the socket lives as long as the relay.
  @spec connections(:gen_tcp.socket(), [pid()]) :: no_return()
  defp connections(listen, pipes) do
    receive do
      {:pipe, pipe} ->
        connections(listen, [pipe | pipes])

      {:go_silent, from} ->
        Enum.each(pipes, &send(&1, :go_silent))
        send(from, :silent)
        connections(listen, pipes)
    end
  end

  @spec accept(:gen_tcp.socket(), :inet.port_number(), pid()) :: no_return()
  defp accept(listen, upstream_port, relay) do
    {:ok, client} = :gen_tcp.accept(listen)

    pipe =
      spawn(fn ->
        receive do
          :go -> open(client, upstream_port)
        end
      end)

    :ok = :gen_tcp.controlling_process(client, pipe)
    send(relay, {:pipe, pipe})
    send(pipe, :go)
    accept(listen, upstream_port, relay)
  end

  @spec open(:gen_tcp.socket(), :inet.port_number()) :: term()
  defp open(client, upstream_port) do
    {:ok, server} = :gen_tcp.connect(~c"localhost", upstream_port, [:binary, active: true])
    :ok = :inet.setopts(client, active: true)
    pipe(client, server, true)
  end

  @spec pipe(:gen_tcp.socket(), :gen_tcp.socket(), boolean()) :: term()
  defp pipe(client, server, passing?) do
    receive do
      {:tcp, ^client, data} ->
        if passing?, do: :gen_tcp.send(server, data)
        pipe(client, server, passing?)

      {:tcp, ^server, data} ->
        if passing?, do: :gen_tcp.send(client, data)
        pipe(client, server, passing?)

      :go_silent ->
        pipe(client, server, false)

      {:tcp_closed, _socket} when passing? ->
        :gen_tcp.close(client)
        :gen_tcp.close(server)

      {:tcp_closed, _socket} ->
        pipe(client, server, false)
    end
  end
end
