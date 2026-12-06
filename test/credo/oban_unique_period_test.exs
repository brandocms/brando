Code.require_file("../../credo/checks/oban_unique_period.ex", __DIR__)

defmodule Brando.Credo.Check.ObanUniquePeriodTest do
  use Credo.Test.Case

  alias Brando.Credo.Check.ObanUniquePeriod

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:credo)
    :ok
  end

  defp issues(source) do
    source
    |> to_source_file("lib/sample.ex")
    |> run_check(ObanUniquePeriod)
  end

  test "flags a worker's unique without a period" do
    """
    defmodule Sample.Worker do
      use Oban.Worker, queue: :default, unique: [keys: [:tenant_prefix], states: :incomplete]
    end
    """
    |> issues()
    |> assert_issue()
  end

  test "flags new/2 calls, piped or not, and through a module attribute" do
    """
    defmodule Sample do
      @unique [fields: [:args]]

      def a(args), do: args |> Sample.Worker.new(unique: [keys: [:id]]) |> Oban.insert()
      def b(args), do: Oban.Job.new(args, worker: Sample.Worker, unique: [states: [:available]])
      def c(args), do: new(args, unique: @unique)
    end
    """
    |> issues()
    |> assert_issues(fn issues -> assert length(issues) == 3 end)
  end

  test "accepts a period, unique: true, and Blueprint unique options" do
    """
    defmodule Sample.Worker do
      use Oban.Worker, unique: [period: :infinity, keys: [:tenant_prefix]]
      @unique [period: 300]

      def a(args), do: args |> new(unique: [period: 60, fields: [:args]]) |> Oban.insert()
      def b(args), do: new(args, unique: true)
      def c(args), do: new(args, unique: @unique)
    end

    defmodule Sample.Page do
      use Brando.Blueprint, application: "Sample", domain: "Pages", schema: "Page"

      attributes do
        attribute :uri, :string, unique: [prevent_collision: :language]
      end
    end
    """
    |> issues()
    |> refute_issues()
  end

  test "resolves a module attribute in its own module, at the point of use" do
    """
    defmodule Sample.A do
      @unique [keys: [:tenant_prefix]]
      use Oban.Worker, unique: @unique
    end

    defmodule Sample.B do
      @unique [period: :infinity]
      use Oban.Worker, unique: @unique
    end

    defmodule Sample.C do
      @unique [period: 60]
      def a(args), do: new(args, unique: @unique)
      @unique [fields: [:args]]
      def b(args), do: new(args, unique: @unique)
    end
    """
    |> issues()
    |> assert_issues(fn issues -> assert Enum.map(issues, & &1.line_no) == [3, 15] end)
  end
end
