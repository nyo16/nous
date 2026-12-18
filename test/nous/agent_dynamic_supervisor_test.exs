defmodule Nous.AgentDynamicSupervisorTest do
  use ExUnit.Case, async: true

  alias Nous.{AgentDynamicSupervisor, AgentRegistry}

  test "a session is unique until its agent terminates" do
    session = "lifecycle-#{System.unique_integer([:positive])}"
    config = %{model: "openai:scripted", instructions: "Manage a session"}
    on_exit(fn -> AgentDynamicSupervisor.stop_agent(session) end)

    assert {:error, :not_found} = AgentRegistry.lookup(session)
    assert {:ok, pid} = AgentDynamicSupervisor.start_agent(session, config)
    assert {:ok, ^pid} = AgentRegistry.lookup(session)
    assert GenServer.whereis(AgentRegistry.via_tuple(session)) == pid

    assert {:error, {:already_started, ^pid}} =
             AgentDynamicSupervisor.start_agent(session, config)

    assert {:ok, ^pid} = AgentDynamicSupervisor.find_agent(session)
    monitor = Process.monitor(pid)
    assert :ok = AgentDynamicSupervisor.stop_agent(session)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}, 1_000
    assert {:error, :not_found} = AgentRegistry.lookup(session)
    assert {:error, :not_found} = AgentDynamicSupervisor.find_agent(session)
    assert {:error, :not_found} = AgentDynamicSupervisor.stop_agent(session)
  end
end
