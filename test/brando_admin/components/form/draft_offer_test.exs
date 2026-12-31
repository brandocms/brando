defmodule BrandoAdmin.Components.Form.DraftOfferTest do
  use ExUnit.Case, async: true

  import Brando.Test.RecoveryDrafts, only: [edit: 3]

  alias Brando.Drafts.RecoveryDraft
  alias Brando.SyncTest.Article
  alias BrandoAdmin.Components.Form.DraftOffer

  # A draft can have it as the page's input does
  test "a field is saved when its input shows the same, whatever its type" do
    entry = %Article{id: 1, title: "One\nTwo", featured: true, year: 5, parent_id: 7}
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, entry: entry}}

    split = fn values ->
      edits = for {name, value} <- values, do: edit(name, value, 1)
      {saved, rest} = DraftOffer.split_saved(socket, %RecoveryDraft{edits: edits, payload: %{}})
      {for(%{address: [name]} <- saved, do: name), for(%{address: [name]} <- rest, do: name)}
    end

    same = [{"title", "One\r\nTwo"}, {"featured", "true"}, {"year", "5"}, {"parent_id", "7"}, {"cover_id", ""}]
    assert split.(same) == {Enum.map(same, &elem(&1, 0)), []}

    others = [{"title", "One Two"}, {"featured", "false"}, {"year", "50"}, {"parent_id", ""}, {"cover_id", "7"}]
    assert split.(others) == {[], Enum.map(others, &elem(&1, 0))}
  end
end
