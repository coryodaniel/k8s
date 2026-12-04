defmodule K8s.Client.MintHTTPProviderTest do
  # async: false - the timeout defaults are application config.
  use ExUnit.Case, async: false

  alias K8s.Client.HTTPError
  alias K8s.Client.MintHTTPProvider, as: MUT
  alias K8s.Test.HTTP2TestServer
  alias K8s.Test.TLSTestServer

  @moduletag capture_log: true

  @ssl [verify: :verify_none]

  @spec uri(:inet.port_number()) :: URI.t()
  defp uri(port), do: URI.parse("https://localhost:#{port}/api")

  @spec request(:inet.port_number(), keyword()) :: K8s.Client.Provider.response_t()
  defp request(port, http_opts \\ []) do
    MUT.request(:get, uri(port), nil, [], Keyword.merge([ssl: @ssl], http_opts))
  end

  @spec put_config(atom(), term()) :: :ok
  defp put_config(key, value) do
    Application.put_env(:k8s, key, value)
    on_exit(fn -> Application.delete_env(:k8s, key) end)
  end

  describe "request/5" do
    test "returns the decoded response" do
      port = TLSTestServer.start(:respond)

      assert {:ok, %{"ok" => "true"}} = request(port)
    end

    test "returns an error when the server closes the connection without answering" do
      port = TLSTestServer.start(:close)

      assert {:error, %HTTPError{}} = request(port)
    end

    test "returns an error when the server closes the connection mid-response" do
      port = TLSTestServer.start(:close_mid_response)

      assert {:error, %HTTPError{}} = request(port)
    end

    test "waits for the response without limit by default" do
      port = TLSTestServer.start(:silent)
      task = Task.async(fn -> request(port) end)

      assert Task.yield(task, 500) == nil
      Task.shutdown(task, :brutal_kill)
    end

    test "gives up after the :recv_timeout option" do
      port = TLSTestServer.start(:silent)

      {micros, result} = :timer.tc(fn -> request(port, recv_timeout: 200) end)

      assert {:error, %HTTPError{message: message}} = result
      assert message =~ "200ms"
      assert micros < 2_000_000
    end

    test "gives up after the configured :recv_timeout" do
      put_config(:recv_timeout, 200)
      port = TLSTestServer.start(:silent)

      assert {:error, %HTTPError{message: message}} = request(port)
      assert message =~ "200ms"
    end

    test "the :recv_timeout option wins over the configured one" do
      put_config(:recv_timeout, 200)
      port = TLSTestServer.start(:silent)
      task = Task.async(fn -> request(port, recv_timeout: :infinity) end)

      assert Task.yield(task, 500) == nil
      Task.shutdown(task, :brutal_kill)
    end

    test "the connection is usable after a request timed out" do
      port = TLSTestServer.start(:silent)

      assert {:error, %HTTPError{}} = request(port, recv_timeout: 100)
      assert {:error, %HTTPError{}} = request(port, recv_timeout: 100)
    end

    test "gives up connecting after the configured :connect_timeout" do
      put_config(:connect_timeout, 200)
      port = TLSTestServer.start(:no_handshake)

      {micros, result} = :timer.tc(fn -> request(port) end)

      assert {:error, %HTTPError{adapter_specific_error: %Mint.TransportError{reason: :timeout}}} =
               result

      assert micros < 2_000_000
    end
  end

  describe "stream/5" do
    test "ends with an error when the server closes the connection without answering" do
      port = TLSTestServer.start(:close)

      {:ok, stream} = MUT.stream(:get, uri(port), nil, [], ssl: @ssl)
      parts = Enum.to_list(stream)

      assert Enum.any?(parts, &match?({:error, _}, &1))
      assert List.last(parts) == :done
    end

    test "is not limited by the configured :recv_timeout" do
      put_config(:recv_timeout, 200)
      port = TLSTestServer.start(:silent)

      task =
        Task.async(fn ->
          {:ok, stream} = MUT.stream(:get, uri(port), nil, [], ssl: @ssl)
          Enum.to_list(stream)
        end)

      assert Task.yield(task, 500) == nil
      Task.shutdown(task, :brutal_kill)
    end

    test "gives up after the :recv_timeout option" do
      port = TLSTestServer.start(:silent)

      {:ok, stream} = MUT.stream(:get, uri(port), nil, [], ssl: @ssl, recv_timeout: 200)

      assert [{:error, %HTTPError{}}, :done] = Enum.to_list(stream)
    end
  end

  describe "over HTTP/2" do
    setup do
      server = start_supervised!({Bandit, HTTP2TestServer.options(self())}, id: :http2_server)
      port = HTTP2TestServer.port(server)

      {:ok, server: server, port: port}
    end

    test "all requests share one connection", %{port: port} do
      assert {:ok, %{"ok" => "true"}} = h2_request(port, "/respond")
      assert {:singleton, adapter} = registered(port)
      assert {:ok, %{"ok" => "true"}} = h2_request(port, "/respond")
      assert {:singleton, ^adapter} = registered(port)
    end

    test "a timed out request is cancelled and the connection stays open", %{port: port} do
      assert {:ok, %{"ok" => "true"}} = h2_request(port, "/respond")
      {:singleton, adapter} = registered(port)

      {micros, result} = :timer.tc(fn -> h2_request(port, "/silent", recv_timeout: 200) end)

      assert {:error, %HTTPError{message: message}} = result
      assert message =~ "200ms"
      assert micros < 2_000_000
      assert_received {:request, "/silent"}

      assert {:ok, %{"ok" => "true"}} = h2_request(port, "/respond")
      assert {:singleton, ^adapter} = registered(port)
      assert :sys.get_state(adapter).requests == %{}
    end

    test "returns an error when the server resets the request", %{port: port} do
      task = Task.async(fn -> h2_request(port, "/reset") end)

      assert {:ok, {:error, %HTTPError{}}} = Task.yield(task, 2_000) || Task.shutdown(task)
    end

    test "returns an error when the server shuts down while a request waits", %{port: port} do
      task = Task.async(fn -> h2_request(port, "/silent") end)
      assert_receive {:request, "/silent"}, 2_000

      stop_supervised!(:http2_server)

      assert {:ok, {:error, %HTTPError{}}} = Task.yield(task, 5_000) || Task.shutdown(task)
    end
  end

  @spec h2_request(:inet.port_number(), binary(), keyword()) :: K8s.Client.Provider.response_t()
  defp h2_request(port, path, http_opts \\ []) do
    uri = URI.parse("https://localhost:#{port}#{path}")
    MUT.request(:get, uri, nil, [], Keyword.merge([ssl: @ssl], http_opts))
  end

  # The registry's entry for the connection to the local server on `port`.
  @spec registered(:inet.port_number()) :: {:singleton | :adapter_pool, pid()} | nil
  defp registered(port) do
    {adapters, _refs} = :sys.get_state(K8s.Client.Mint.ConnectionRegistry)

    Enum.find_value(adapters, fn
      {{:https, "localhost", ^port, _opts}, entry} -> entry
      _other -> nil
    end)
  end
end
