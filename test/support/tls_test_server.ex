defmodule K8s.Test.TLSTestServer do
  @moduledoc """
  A TLS server on a local port that answers every connection the same way.
  It speaks just enough HTTP/1.1 to exercise `K8s.Client.MintHTTPProvider`
  against a server that misbehaves.

  Behaviours, applied once a request's headers have been read:

    * `:respond` - answers `200` with a JSON body and keeps the connection open
    * `:close` - closes the connection without answering
    * `:close_mid_response` - sends the status line and headers, then closes
    * `:silent` - never answers

  `:no_handshake` accepts the TCP connection and never starts TLS.
  """

  @type behaviour_t :: :respond | :close | :close_mid_response | :silent | :no_handshake

  @doc """
  Starts the server and returns the port it listens on. The server is not
  tied to the calling process: it runs until the VM stops, so a connection
  pool opened against it never finds its port closed or reused.
  """
  @spec start(behaviour_t()) :: :inet.port_number()
  def start(behaviour) do
    parent = self()
    spawn(fn -> listen(behaviour, parent) end)

    receive do
      {:listening, port} -> port
    end
  end

  @spec listen(behaviour_t(), pid()) :: no_return()
  defp listen(:no_handshake, parent) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    send(parent, {:listening, port})
    hold_tcp(listen, [])
  end

  defp listen(behaviour, parent) do
    {:ok, listen} = :ssl.listen(0, [:binary, active: false, reuseaddr: true] ++ identity())
    {:ok, {_address, port}} = :ssl.sockname(listen)
    send(parent, {:listening, port})
    accept(listen, behaviour)
  end

  @doc """
  A throwaway certificate and key as `:ssl` options. Clients connect with
  `verify: :verify_none`.
  """
  @spec identity() :: keyword()
  def identity do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: key, intermediates: [], peer: key}

    %{server_chain: chain, client_chain: chain}
    |> :public_key.pkix_test_data()
    |> Map.fetch!(:server_config)
    |> Keyword.take([:cert, :key])
  end

  @spec hold_tcp(:gen_tcp.socket(), [:gen_tcp.socket()]) :: no_return()
  defp hold_tcp(listen, sockets) do
    {:ok, socket} = :gen_tcp.accept(listen)
    hold_tcp(listen, [socket | sockets])
  end

  @spec accept(:ssl.sslsocket(), behaviour_t()) :: no_return()
  defp accept(listen, behaviour) do
    {:ok, transport} = :ssl.transport_accept(listen)

    handler =
      spawn(fn ->
        receive do
          :go -> serve(transport, behaviour)
        end
      end)

    :ok = :ssl.controlling_process(transport, handler)
    send(handler, :go)
    accept(listen, behaviour)
  end

  @spec serve(:ssl.sslsocket(), behaviour_t()) :: term()
  defp serve(transport, behaviour) do
    with {:ok, socket} <- :ssl.handshake(transport, 5_000) do
      requests(socket, behaviour, "")
    end
  end

  @spec requests(:ssl.sslsocket(), behaviour_t(), binary()) :: term()
  defp requests(socket, behaviour, buffer) do
    case :ssl.recv(socket, 0) do
      {:ok, data} ->
        buffer = buffer <> data

        if String.contains?(buffer, "\r\n\r\n") do
          answer(socket, behaviour)
        else
          requests(socket, behaviour, buffer)
        end

      {:error, _closed} ->
        :ok
    end
  end

  @spec answer(:ssl.sslsocket(), behaviour_t()) :: term()
  defp answer(socket, :respond) do
    :ssl.send(socket, [
      "HTTP/1.1 200 OK\r\n",
      "content-type: application/json\r\n",
      "content-length: 13\r\n\r\n",
      ~s({"ok":"true"})
    ])

    requests(socket, :respond, "")
  end

  defp answer(socket, :close), do: :ssl.close(socket)

  defp answer(socket, :close_mid_response) do
    :ssl.send(socket, [
      "HTTP/1.1 200 OK\r\n",
      "content-type: application/json\r\n",
      "content-length: 13\r\n\r\n"
    ])

    :ssl.close(socket)
  end

  defp answer(socket, :silent) do
    receive do
      :never -> :ssl.close(socket)
    end
  end
end
