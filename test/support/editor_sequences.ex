defmodule Brando.Test.EditorSequences do
  @moduledoc """
  Plays sequences of steps that are drawn, for the sweeps over what editors do
  (`BrandoAdmin.WorkingCopyDocumentsTest`, `BrandoAdmin.EntryPlacesSweepTest`).

  `play` gets the steps, or how many to draw, keeps those it has taken in the process
  dictionary under `:steps`, and gives the first problem, or nil.
  """
  import ExUnit.Assertions, only: [flunk: 1]

  @doc "The sequences `SWEEP` asks for (`1..50`), or `default`."
  @spec runs(Range.t()) :: Range.t()
  def runs(default) do
    case "SWEEP" |> System.get_env("") |> String.split("..") |> Enum.map(&Integer.parse/1) do
      [{first, ""}, {last, ""}] -> first..last
      _ -> default
    end
  end

  @doc """
  Fails with the steps and the problem when `play` finds one. With `SHRINK` it leaves
  out steps first, as long as it fails in the same way: with the same one of `kinds` in it.
  """
  @spec sound(list() | pos_integer(), (list() | pos_integer() -> String.t() | nil), [String.t()]) :: nil
  def sound(steps, play, kinds) do
    with problem when problem != nil <- play.(steps) do
      steps = Process.get(:steps)
      {steps, problem} = if System.get_env("SHRINK"), do: shrink(steps, problem, play, kinds), else: {steps, problem}
      flunk("#{inspect(steps, limit: :infinity, width: 110)}\n\n#{problem}")
    end
  end

  # Fewer steps that still fail in the same way, or as few as there was time for before
  # the test's database is taken away: without half of them, a quarter, and so on
  defp shrink(steps, problem, play, kinds) do
    until = System.monotonic_time(:second) + 90
    fewer({steps, problem}, max(div(length(steps), 2), 1), 0, {play, kinds, until})
  end

  defp fewer({steps, problem} = found, size, at, {play, kinds, until} = how) do
    cond do
      System.monotonic_time(:second) > until ->
        found

      at >= length(steps) and size == 1 ->
        found

      at >= length(steps) ->
        fewer(found, div(size, 2), 0, how)

      true ->
        left = Enum.take(steps, at) ++ Enum.drop(steps, at + size)
        again = if left != [], do: play.(left)

        if again && like(again, kinds) == like(problem, kinds),
          do: fewer({Process.get(:steps), again}, size, at, how),
          else: fewer(found, size, at + size, how)
    end
  end

  defp like(problem, kinds), do: Enum.find(kinds, &(problem =~ &1))

  @doc "One of `steps`, each with its weight: `[{3, step}]`."
  @spec pick([{pos_integer(), step}]) :: step when step: term()
  def pick(steps) do
    at = steps |> Enum.map(&elem(&1, 0)) |> Enum.sum() |> :rand.uniform()

    Enum.reduce_while(steps, at, fn {weight, step}, at ->
      if at <= weight, do: {:halt, step}, else: {:cont, at - weight}
    end)
  end

  @doc "Lets go of every message that the pages of a sequence have left."
  def drop_messages do
    receive do
      _ -> drop_messages()
    after
      0 -> :ok
    end
  end
end
