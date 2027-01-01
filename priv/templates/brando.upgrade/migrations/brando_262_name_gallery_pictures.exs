defmodule Brando.Repo.Migrations.Brando262NameGalleryPictures do
  use Ecto.Migration

  @moduledoc """
  `galleries_gallery_objects.uid` names a picture in a block's gallery, before it
  is stored and wherever it is stored anew. The ones that have none go by their ID
  (`Brando.Galleries.GalleryObject.name/1`), so there is nothing to fill in.

  The drafts of `brando_261` name pictures by it. Rolled back with that one, this goes
  first, and is refused for the same reason.
  """

  def up do
    for prefix <- prefixes() do
      alter table(:galleries_gallery_objects, prefix: prefix) do
        add_if_not_exists :uid, :text
      end
    end
  end

  def down do
    for prefix <- prefixes() do
      alter table(:galleries_gallery_objects, prefix: prefix) do
        remove_if_exists :uid, :text
      end
    end

    # Before the drafts' tables are locked: a save writes a gallery first, and its draft
    # after. The refusal brings the names back.
    flush()
    refuse_while_unsaved!()
  end

  # As `brando_261` is
  defp refuse_while_unsaved! do
    %{rows: [[drafts?]]} =
      repo().query!("SELECT to_regclass('public.entry_recovery_drafts') IS NOT NULL")

    if drafts? do
      repo().query!("""
      LOCK TABLE public.environments, public.users,
        public.entry_recovery_drafts, public.entry_recovery_edits IN ACCESS EXCLUSIVE MODE
      """)

      %{rows: [[open]]} =
        repo().query!("SELECT count(*) FROM public.entry_recovery_drafts WHERE status = 'open'")

      if open > 0 do
        raise "public.entry_recovery_drafts holds #{open} drafts with unsaved work, which migrating down would delete. " <>
                "Have their editors save or discard them first."
      end
    end
  end

  # Every site environment, or only the one named by the migrator's prefix:
  # `Brando.Environments.ArchiveUpgrade` runs this again in an archive
  # restored from before it ran.
  defp prefixes do
    case prefix() do
      "tenant_" <> _ = environment ->
        [environment]

      _ ->
        %{rows: rows} =
          repo().query!(
            "SELECT nspname FROM pg_namespace WHERE nspname = 'public' OR nspname ~ '^tenant_[a-z0-9-]+_[a-z0-9-]+$'"
          )

        Enum.map(rows, &hd/1)
    end
  end
end
