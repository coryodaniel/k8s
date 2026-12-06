defmodule K8s.Client.Mint.ConnectionRegistryTest do
  # async: false - the registry is one named process shared by all tests.
  use ExUnit.Case, async: false

  alias K8s.Client.Mint.ConnectionRegistry, as: MUT
  alias K8s.Client.Mint.HTTPAdapter
  alias K8s.Client.MintHTTPProvider
  alias K8s.Test.HTTP2TestServer

  @moduletag capture_log: true

  @ssl [verify: :verify_none]

  setup do
    server = start_supervised!({Bandit, HTTP2TestServer.options(self())}, id: :http2_server)

    {:ok, port: HTTP2TestServer.port(server)}
  end

  describe "the first requests to a server" do
    test "made at the same time open one connection", %{port: port} do
      results =
        1..50
        |> Enum.map(fn _n -> Task.async(fn -> request(port) end) end)
        |> Task.await_many(10_000)

      assert Enum.all?(results, &match?({:ok, %{"ok" => "true"}}, &1))
      assert [_one] = live(port)
      assert_invariants(port)
    end
  end

  describe "a connection that stops" do
    test "is forgotten and the next request opens another", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)

      stop(first)

      assert current(port) == nil
      assert_invariants(port)

      {:ok, _body} = request(port)
      assert current(port) != first
      assert_invariants(port)
    end
  end

  describe "a connection that is stood down" do
    test "closes itself at once when it carries no requests", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)
      monitor = Process.monitor(first)

      MUT.stand_down(key(port), first)

      assert_receive {:DOWN, ^monitor, :process, ^first, :normal}, 1_000
      assert live(port) == []
      assert_invariants(port)
    end

    test "retires while it carries a request and closes when that ends", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)
      held = hold_request(port)

      MUT.stand_down(key(port), first)

      assert retiring(port) == [first]
      assert current(port) == nil
      assert Process.alive?(first)
      assert_invariants(port)

      {:ok, _body} = request(port)
      second = current(port)
      assert second != first
      assert retiring(port) == [first]
      assert_invariants(port)

      monitor = Process.monitor(first)
      release(held)

      assert_receive {:DOWN, ^monitor, :process, ^first, :normal}, 1_000
      assert retiring(port) == []
      assert current(port) == second
      assert live(port) == [second]
      assert_invariants(port)
    end

    test "stopping later leaves the connection that replaced it current", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)
      _held = hold_request(port)
      MUT.stand_down(key(port), first)
      {:ok, _body} = request(port)
      second = current(port)

      stop(first)

      assert current(port) == second
      {:ok, _body} = request(port)
      assert current(port) == second
      assert live(port) == [second]
      assert_invariants(port)
    end

    test "being stood down again, late, leaves its replacement current", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)
      _held = hold_request(port)

      # Two callers find the same connection no longer taking requests. The
      # first one's report is handled and its request opens another...
      MUT.stand_down(key(port), first)
      {:ok, _body} = request(port)
      second = current(port)

      # ...before the second caller's report of the same connection arrives.
      MUT.stand_down(key(port), first)

      assert current(port) == second
      assert retiring(port) == [first]
      {:ok, _body} = request(port)
      assert current(port) == second
      assert_invariants(port)
    end

    test "is never current again", %{port: port} do
      {:ok, _body} = request(port)
      first = current(port)
      _held = hold_request(port)
      MUT.stand_down(key(port), first)

      for _n <- 1..5 do
        {:ok, _body} = request(port)
        assert current(port) != first
      end

      assert retiring(port) == [first]
      assert_invariants(port)
    end
  end

  describe "any sequence of requests, stand-downs and stops" do
    test "keeps every connection in exactly one table", %{port: port} do
      seed = ExUnit.configuration()[:seed]
      :rand.seed(:exsss, {seed, seed, seed})

      Enum.reduce(1..150, [], fn step, held ->
        operation = Enum.random([:request, :request, :hold, :release, :stand_down, :late, :stop])
        held = apply_operation(operation, port, held)
        assert_invariants(port, "step #{step} (#{operation}), seed #{seed}")
        held
      end)
    end
  end

  # One operation of the random sequence. `held` is the requests that are
  # being kept waiting, each on the connection that was current at the time.
  @spec apply_operation(atom(), :inet.port_number(), [Task.t()]) :: [Task.t()]
  defp apply_operation(:request, port, held) do
    {:ok, _body} = request(port)
    held
  end

  defp apply_operation(:hold, port, held), do: [hold_request(port) | held]

  defp apply_operation(:release, _port, []), do: []

  defp apply_operation(:release, _port, held) do
    task = Enum.random(held)
    release(task)
    List.delete(held, task)
  end

  defp apply_operation(:stand_down, port, held) do
    if pid = current(port), do: MUT.stand_down(key(port), pid)
    held
  end

  # A report about a connection that was already stood down.
  defp apply_operation(:late, port, held) do
    case retiring(port) do
      [] -> :ok
      pids -> MUT.stand_down(key(port), Enum.random(pids))
    end

    held
  end

  defp apply_operation(:stop, port, held) do
    case live(port) do
      [] -> :ok
      pids -> stop(Enum.random(pids))
    end

    held
  end

  # What must hold of the registry's tables whenever it is at rest.
  @spec assert_invariants(:inet.port_number(), binary()) :: :ok
  defp assert_invariants(port, context \\ "") do
    live = live(port)
    %MUT{current: current, retiring: retiring} = MUT.connections()

    current_pids =
      for {{:https, "localhost", ^port, _opts}, {_type, pid}} <- current, do: pid

    retiring_pids = for {pid, {:https, "localhost", ^port, _opts}} <- retiring, do: pid

    assert length(current_pids) <= 1, "more than one current connection. #{context}"

    assert current_pids -- retiring_pids == current_pids,
           "a connection is both current and retiring. #{context}"

    assert Enum.sort(live) == Enum.sort(current_pids ++ retiring_pids),
           "live connections #{inspect(live)} are not exactly the current " <>
             "#{inspect(current_pids)} and retiring #{inspect(retiring_pids)} ones. #{context}"

    :ok
  end

  @spec request(:inet.port_number()) :: K8s.Client.Provider.response_t()
  defp request(port) do
    uri = URI.parse("https://localhost:#{port}/respond")
    MintHTTPProvider.request(:get, uri, nil, [], ssl: @ssl)
  end

  # A request the server never answers, waiting on the current connection.
  @spec hold_request(:inet.port_number()) :: Task.t()
  defp hold_request(port) do
    task =
      Task.async(fn ->
        uri = URI.parse("https://localhost:#{port}/silent")
        MintHTTPProvider.request(:get, uri, nil, [], ssl: @ssl)
      end)

    assert_receive {:request, "/silent"}, 2_000
    task
  end

  # Ends a held request the way its caller going away does, and waits until
  # the connections have seen it.
  @spec release(Task.t()) :: :ok
  defp release(task) do
    Task.shutdown(task, :brutal_kill)
    settle()
  end

  @spec stop(pid()) :: :ok
  defp stop(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000
    settle()
  end

  # Lets every connection handle what it was sent, then the registry, twice:
  # a connection that closes on the first pass is forgotten on the second.
  @spec settle() :: :ok
  defp settle do
    for _pass <- 1..2 do
      for pid <- adapters(), do: state_of(pid)
      _ = MUT.connections()
    end

    :ok
  end

  @spec key(:inet.port_number()) :: HTTPAdapter.connection_args_t()
  defp key(port) do
    HTTPAdapter.connection_args(URI.parse("https://localhost:#{port}"), transport_opts: @ssl)
  end

  @spec current(:inet.port_number()) :: pid() | nil
  defp current(port) do
    settle()

    case MUT.connections().current[key(port)] do
      {_type, pid} -> pid
      nil -> nil
    end
  end

  @spec retiring(:inet.port_number()) :: [pid()]
  defp retiring(port) do
    settle()
    key = key(port)
    for {pid, ^key} <- MUT.connections().retiring, do: pid
  end

  # Every live connection process to the local server on `port`.
  @spec live(:inet.port_number()) :: [pid()]
  defp live(port) do
    settle()

    for pid <- adapters(),
        match?(%{conn: %{port: ^port}}, state_of(pid)),
        Process.alive?(pid) do
      pid
    end
  end

  # The state of a connection process, `nil` when it has stopped.
  @spec state_of(pid()) :: HTTPAdapter.t() | nil
  defp state_of(pid) do
    :sys.get_state(pid)
  catch
    :exit, _stopped -> nil
  end

  @spec adapters() :: [pid()]
  defp adapters do
    for {_id, pid, _type, _modules} <-
          DynamicSupervisor.which_children(K8s.Client.Mint.ConnectionSupervisor),
        is_pid(pid) do
      pid
    end
  end
end
