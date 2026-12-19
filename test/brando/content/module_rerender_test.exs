defmodule Brando.Content.ModuleRerenderTest do
  @moduledoc """
  A module save syncs the blocks using it and re-renders the entries that hold
  them, from scratch (Oban runs inline here). Blocks inside a multi block are
  reached through their root.
  """
  # Grouped, one at a time, with the other modules that call
  # ProposalFixtures.context/0: its pages no longer share a URI (#4223), and
  # what else these modules share has not been audited
  use ExUnit.Case, async: true, group: :shared_locks
  use Brando.ConnCase

  alias Brando.Content.Blocks
  alias Brando.Pages.Page
  alias Brando.Repo

  # A Text block and a Projects multi block holding three Project blocks
  # (Alpha, Beta, Gamma) on the page "Work".
  setup do
    Brando.ProposalFixtures.multi_context(Brando.ProposalFixtures.context())
  end

  defp rendered_blocks(page), do: Repo.get!(Page, page.id).rendered_blocks

  test "a change to a module nested in a multi block re-renders the entry", c do
    c.project_module
    |> Ecto.Changeset.change(code: ~s(<article class="reworked">{% ref refs.info %}</article>))
    |> Repo.update!()

    Blocks.render_entries_with_module_id(c.project_module.id)

    html = rendered_blocks(c.work)
    assert html =~ ~s(<section class="projects">)
    assert html =~ ~s(<article class="reworked">)
    for name <- ~w(Alpha Beta Gamma), do: assert(html =~ name)
    assert html =~ "Work intro"
  end

  test "syncing returns every block for rendering even when the rows already match", c do
    id = c.project_module.id
    ids = Enum.sort(Blocks.list_block_ids_using_module(id, :local))

    assert length(ids) == 3
    # The fixture creates unstamped blocks. Bring them up to date first.
    Blocks.sync_blocks(ids, id)

    assert Enum.sort(Blocks.refresh_module_in_blocks(id)) == ids
    assert Enum.sort(Blocks.sync_blocks(ids, id)) == ids
  end
end
