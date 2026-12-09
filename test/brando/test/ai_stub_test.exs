defmodule Brando.AIStubTest do
  use ExUnit.Case, async: true

  import Brando.Test.Support, only: [put_test_env: 2]

  # The value a process outside the test sees: one that does not carry the
  # test in its `$callers`, as a GenServer or an `on_exit` callback
  defp outside(fun) do
    test = self()
    spawn(fn -> send(test, {:outside, fun.()}) end)
    assert_receive {:outside, value}
    value
  end

  test "configure/0 sets Brando.AI for the test and what it starts, not for the node" do
    node_value = Application.get_env(:brando, Brando.AI)
    Brando.AIStub.configure()

    assert Brando.AI.configured?()
    assert Task.await(Task.async(&Brando.AI.configured?/0))

    assert Application.get_env(:brando, Brando.AI) == node_value
    assert outside(fn -> Brando.config(Brando.AI) end) == node_value
  end

  test "Brando.AI.Agent's configuration is set for the test, not for the node" do
    node_value = Application.get_env(:brando, Brando.AI.Agent)
    put_test_env(Brando.AI.Agent, model: "openai:gpt-4o-mini")

    assert Brando.AI.Agent.config()[:model] == "openai:gpt-4o-mini"
    assert Application.get_env(:brando, Brando.AI.Agent) == node_value
    assert outside(fn -> Brando.config(Brando.AI.Agent) end) == node_value
  end
end
