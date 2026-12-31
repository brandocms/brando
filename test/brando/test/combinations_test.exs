defmodule Brando.Test.CombinationsTest do
  use ExUnit.Case, async: true

  import Brando.Test.Combinations

  test "a run has each value of every setting, and leaves out the other combinations" do
    all = combinations([[:a, :b], [1, 2, 3]])
    assert Enum.map(all, &elem(&1, 0)) == [[:a, 1], [:a, 2], [:a, 3], [:b, 1], [:b, 2], [:b, 3]]
    assert for({values, false} <- all, do: values) == [[:a, 1], [:a, 3], [:b, 2]]
  end

  test "settings with as many values each are paired off" do
    assert for({values, false} <- combinations([[true, false], [:x, :y], [1, 2]]), do: values) ==
             [[true, :x, 1], [false, :y, 2]]
  end
end
