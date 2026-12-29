defmodule Brando.Migrations.Brando260AddUndoToContentProposalReceiptsTest do
  # Not async: its DDL locks public.content_proposal_receipts until the test ends
  use Brando.ConnCase

  import Brando.MigrationTemplates, only: [down: 2, query!: 1, rows: 1, up: 1]

  @template "brando_260_add_undo_to_content_proposal_receipts.exs"

  # Undo reads a receipt with nothing kept as one from before (Baseline.source/5)
  test "a receipt from before has nothing kept for undo, and rolling back keeps it" do
    query!("ALTER TABLE public.content_proposal_receipts DROP COLUMN undo")

    query!("""
    INSERT INTO public.content_proposal_receipts (id, version, scope, actor_id, before, "after", mappings, inserted_at, updated_at)
    VALUES (gen_random_uuid(), 1, 'here', #{Brando.Factory.insert(:random_user).id}, '{"MyApp.Page:1": {"revision": 0}}', '{}', '{}', now(), now())
    """)

    version = up(@template)
    assert rows("SELECT undo, before->'MyApp.Page:1'->>'revision' FROM public.content_proposal_receipts") == [[nil, "0"]]

    down(@template, version)
    assert rows("SELECT before->'MyApp.Page:1'->>'revision' FROM public.content_proposal_receipts") == [["0"]]

    assert rows(
             "SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'content_proposal_receipts' AND column_name = 'undo'"
           ) == []
  end
end
