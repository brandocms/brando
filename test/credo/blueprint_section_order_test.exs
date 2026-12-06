Code.require_file("../../credo/checks/blueprint_section_order.ex", __DIR__)

defmodule Brando.Credo.Check.BlueprintSectionOrderTest do
  use Credo.Test.Case

  alias Brando.Credo.Check.BlueprintSectionOrder

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:credo)
    :ok
  end

  defp issues(source) do
    source
    |> to_source_file("lib/sample.ex")
    |> run_check(BlueprintSectionOrder)
  end

  test "accepts the sections in order, with other declarations between them" do
    """
    defmodule Sample.Project do
      use Brando.Blueprint, application: "Sample", domain: "Projects", schema: "Project"

      trait Brando.Trait.Sequenced
      identifier "{{ entry.title }}"

      attributes do
        attribute :title, :string
      end

      assets do
        asset :cover, :image
      end

      translations do
      end

      relations do
        relation :creator, :belongs_to, module: Brando.Users.User
      end

      listings do
        listing do
        end
      end

      forms do
        form do
        end
      end
    end
    """
    |> issues()
    |> refute_issues()
  end

  test "accepts a Blueprint that leaves sections out" do
    """
    defmodule Sample.Tag do
      use Brando.Blueprint, application: "Sample", domain: "Projects", schema: "Tag"

      attributes do
        attribute :name, :string
      end

      forms do
        form do
        end
      end
    end
    """
    |> issues()
    |> refute_issues()
  end

  test "flags forms above listings, and relations below assets' successor" do
    """
    defmodule Sample.Project do
      use Brando.Blueprint, application: "Sample", domain: "Projects", schema: "Project"

      attributes do
      end

      forms do
        form do
        end
      end

      listings do
        listing do
        end
      end

      relations do
      end
    end
    """
    |> issues()
    |> assert_issues(fn issues ->
      assert Enum.map(issues, & &1.trigger) == ["listings", "relations"]
      assert Enum.map(issues, & &1.line_no) == [12, 17]
    end)
  end

  test "flags attributes declared after assets" do
    """
    defmodule Sample.Project do
      use Brando.Blueprint, application: "Sample", domain: "Projects", schema: "Project"

      assets do
      end

      attributes do
      end
    end
    """
    |> issues()
    |> assert_issue(fn issue -> assert issue.trigger == "attributes" end)
  end

  test "ignores modules that are not Blueprints, and calls without a do block" do
    """
    defmodule Sample.Helpers do
      def forms(x), do: x

      def run do
        forms(1)
        attributes(2)
      end

      forms do
      end

      attributes do
      end
    end
    """
    |> issues()
    |> refute_issues()
  end

  test "checks each Blueprint module in a file on its own" do
    """
    defmodule Sample.One do
      use Brando.Blueprint, application: "Sample", domain: "A", schema: "One"

      forms do
      end
    end

    defmodule Sample.Two do
      use Brando.Blueprint, application: "Sample", domain: "A", schema: "Two"

      attributes do
      end
    end
    """
    |> issues()
    |> refute_issues()
  end
end
