defmodule Brando.Repo.Migrations.Brando261AddEntryRecovery do
  use Ecto.Migration

  # Unsaved work, one draft per account, named form, entry and edit session:
  # a header and one row per address with its latest value. A closed draft's
  # rows are kept without their values, so a late write cannot bring it back
  # (`Brando.Drafts.Store`).
  #
  # `environments.content_id` names the content in an environment's schema. An
  # environment copy replaces the content under the same schema name, and IDs
  # in the new content may be another entry's.
  #
  # Unsaved copies in `entry_drafts` no longer expire. The previous release
  # purges by `expires_at` alone, so theirs moves out of its reach.
  #
  # `galleries_gallery_objects.uid` names a picture in a block's gallery, before
  # it is stored and wherever it is stored anew. The ones without one go by
  # their ID (`Brando.Galleries.GalleryObject.name/1`).
  def up do
    create_if_not_exists table(:entry_recovery_drafts, primary_key: false, prefix: "public") do
      add :id, :uuid, primary_key: true
      add :owner_id, references(:users, prefix: "public", on_delete: :delete_all), null: false
      add :scope, :text, null: false
      add :entry_type, :text, null: false
      add :entry_id, :bigint
      add :form_name, :text, null: false
      add :creation_id, :uuid
      add :copy_id, :uuid
      add :content_id, :uuid
      add :writer, :uuid, null: false
      add :status, :text, null: false, default: "open"
      add :next_id, :uuid
      add :payload, :map, null: false, default: %{}
      add :payload_operation, :bigint
      add :dismissed_at, :utc_datetime_usec
      add :closed_at, :utc_datetime_usec
    end

    create_if_not_exists index(:entry_recovery_drafts, [:owner_id, :entry_type, :entry_id],
                           prefix: "public"
                         )

    create_if_not_exists index(:entry_recovery_drafts, [:entry_type, :entry_id], prefix: "public")

    # The first save's receipt: a new entry is created once
    create_if_not_exists unique_index(:entry_recovery_drafts, [:creation_id],
                           where: "entry_id IS NOT NULL",
                           prefix: "public"
                         )

    create_if_not_exists table(:entry_recovery_edits, primary_key: false, prefix: "public") do
      add :draft_id,
          references(:entry_recovery_drafts,
            type: :uuid,
            prefix: "public",
            on_delete: :delete_all
          ),
          primary_key: true

      add :address, :text, primary_key: true
      add :value, :map
      add :base, :text
      add :label, :text
      add :operation, :bigint, null: false
      add :streams, :map, null: false, default: %{}
      add :collected, :bigint
      add :updated_at, :utc_datetime_usec, null: false
    end

    # Not gen_random_uuid(), which PostgreSQL 12 lacks. The previous release
    # creates environments without naming the column.
    alter table(:environments, prefix: "public") do
      add_if_not_exists :content_id, :uuid,
        null: false,
        default: fragment("md5(random()::text || clock_timestamp()::text)::uuid")
    end

    execute """
    UPDATE public.entry_drafts SET expires_at = '9999-12-31'
    WHERE resolved_at IS NULL AND discarded_at IS NULL
    """

    alter table(:galleries_gallery_objects), do: add_if_not_exists(:uid, :text)
  end

  def down do
    # Before the drafts' tables are locked: a save writes a gallery first
    alter table(:galleries_gallery_objects), do: remove_if_exists(:uid, :text)
    flush()
    refuse_while_unsaved!()
    alter table(:environments, prefix: "public"), do: remove_if_exists(:content_id, :uuid)
    drop_if_exists table(:entry_recovery_edits, prefix: "public")
    drop_if_exists table(:entry_recovery_drafts, prefix: "public")
  end

  # The previous release cannot read these drafts, and dropping the tables
  # would delete them. A write under way commits first, and is counted: every
  # table this changes is locked before, in the order a write uses them.
  defp refuse_while_unsaved! do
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
