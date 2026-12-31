defmodule Brando.Test.Combinations do
  @moduledoc """
  A test that is run with several settings (shared text on or off, a block at
  the root or in another, who is first) and has a test for each combination of
  them. Where the combinations differ in what they start from and not in the
  code they run, a run takes each value once:

      for {[level, first], more?} <- combinations([[:root, :child], [:editor, :colleague, :nobody]]) do
        @tag level: level, first: first, every_combination: more?
        test "… in a \#{level}, \#{first} first", c do

  They are paired by position, so the values that matter most together go first in
  their settings: an editor without a superuser's rights with shared typing on.

  The rest have the tag `every_combination: true`, which a run leaves out and
  says so (`Brando.Test.GatedSuites`). `mix test --include every_combination`
  runs them too, and so does `.github/workflows/every-combination.yml`, once
  a week.
  """

  @doc """
  Every combination of a value of each of `settings`, in order, and whether it
  is one of those left out by default. The values are dealt out in turn, so
  that the ones that stay have each value of every setting: of `[:a, :b]` and
  `[1, 2, 3]`, they are `[:a, 1]`, `[:b, 2]` and `[:a, 3]`.
  """
  @spec combinations([[term()]]) :: [{[term()], boolean()}]
  def combinations(settings) do
    longest = settings |> Enum.map(&length/1) |> Enum.max()
    kept = for n <- 0..(longest - 1), do: Enum.map(settings, &rem(n, length(&1)))

    for places <- product(Enum.map(settings, &Enum.to_list(0..(length(&1) - 1)))),
        do: {Enum.zip_with(settings, places, &Enum.at/2), places not in kept}
  end

  defp product([]), do: [[]]
  defp product([values | rest]), do: for(value <- values, others <- product(rest), do: [value | others])
end
