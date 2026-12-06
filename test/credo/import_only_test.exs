Code.require_file("../../credo/checks/import_only.ex", __DIR__)

defmodule Brando.Credo.Check.ImportOnlyTest do
  use Credo.Test.Case

  alias Brando.Credo.Check.ImportOnly

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:credo)
    :ok
  end

  defp issues(source, params \\ []) do
    source
    |> to_source_file("lib/sample.ex")
    |> run_check(ImportOnly, params)
  end

  test "flags a bare import" do
    """
    defmodule Sample do
      import Ecto.Query
      import Ecto.Changeset, warn: false
    end
    """
    |> issues()
    |> assert_issues(fn issues ->
      assert [query, changeset] = issues
      assert query.message =~ "import Ecto.Query, only:"
      assert changeset.message =~ "import Ecto.Changeset, only:"
    end)
  end

  test "accepts an import with only:" do
    """
    defmodule Sample do
      import Ecto.Query, only: [from: 2]
      import Phoenix.Component, only: :macros
    end
    """
    |> issues()
    |> refute_issues()
  end

  test "accepts the allowed modules" do
    """
    defmodule Sample do
      import NimbleParsec
    end
    """
    |> issues(allowed: ["NimbleParsec"])
    |> refute_issues()
  end

  test "leaves imports inside a quote alone, and reads an alias on __MODULE__" do
    """
    defmodule Sample do
      import __MODULE__.Helpers

      defmacro __using__(_) do
        quote do
          import Plug.Conn
        end
      end
    end
    """
    |> issues()
    |> assert_issue(fn issue -> assert issue.message =~ "__MODULE__.Helpers" end)
  end
end
