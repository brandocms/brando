defmodule BrandoAdmin.AssistantApplyFailureTest do
  # An apply that fails on an exception Brando did not foresee is shown in
  # the review as a failed apply, and the review stays up. Before, the
  # exception took the LiveView down and the review showed nothing of it.
  # Grouped, one at a time: ProposalFixtures.context/0 inserts the pages "identity" and
  # "naming", whose URIs concurrent transactions would wait on; and
  # it takes the authorization lock (Brando.Authorization.Groups.lock!/0),
  # which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks

  alias Brando.Content.Proposals.{Record, Tools}
  alias Brando.Test.Users, as: TestUsers

  # The exception is logged
  @moduletag :capture_log

  setup do
    Brando.ProposalFixtures.context()
  end

  # A link's text has room for 255 characters in the database, which no
  # check before it knows: the block's save fails with an error the apply
  # does not name.
  test "an apply that fails for a reason Brando did not foresee shows as a failed apply", c do
    editor = TestUsers.insert_user(role: :editor)

    module =
      Brando.ProposalFixtures.module!(c.user, "Button", "<p>{% link to %}</p>",
        vars: [%{type: "link", key: "to", label: "To"}]
      )

    op = %{
      "op" => "insert_block",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
      "module" => "local:#{module.id}",
      "values" => %{"to" => %{"link" => "https://example.com", "text" => String.duplicate("a", 256)}}
    }

    context = %Tools.Context{actor: editor, origin: :mcp, client: "Claude Code"}

    {:ok, %{proposal_id: id}} =
      Tools.call("prepare_proposal", %{"summary" => "A long link text", "operations" => [op]}, context)

    blocks = Repo.aggregate(Brando.Content.Block, :count)
    {:ok, view, _} = live(log_in_user(build_conn(), editor), "/admin/assistant/connected/#{id}")
    view |> element("button.assistant-apply") |> render_click()

    assert has_element?(view, "#proposal-#{id} .assistant-feedback.is-error")
    assert has_element?(view, "button.assistant-apply")
    assert Repo.get!(Record, id).status == "approved"
    assert Repo.aggregate(Brando.Content.Block, :count) == blocks
  end
end
