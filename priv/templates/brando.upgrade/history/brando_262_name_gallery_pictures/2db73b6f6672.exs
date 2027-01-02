defmodule Brando.Repo.Migrations.Brando262NameGalleryPictures do
  use Ecto.Migration

  @moduledoc """
  `galleries_gallery_objects.uid` names a picture in a block's gallery, before it
  is stored and wherever it is stored anew. The ones that have none go by their ID
  (`Brando.Galleries.GalleryObject.name/1`), so there is nothing to fill in.

  The drafts of `brando_261` name pictures by it. Rolled back with that one, this goes
  first, and is refused for the same reason.

  A variable goes by its key. Of those with one key in a block, a table row, a module
  or a table template, the last one prints, and keeps it: the others get `key__2`,
  `key__3` and on, or the next number nothing there has. They keep their place and all
  that is in them, and what prints is the same. How many it was, and of which modules
  and table templates, is logged. Rolling back leaves the keys.
  """

  require Logger

  def up do
    # Every variable is read, which takes longer the more there are. Each page that shows a
    # gallery waits from the change of that table until this is over, so they are read before.
    repeated = for prefix <- prefixes(), repeated_keys(prefix) != [], do: prefix

    for prefix <- prefixes() do
      alter table(:galleries_gallery_objects, prefix: prefix) do
        add_if_not_exists :uid, :text
      end
    end

    # In the order a save writes them in, and read again, as one can have written since
    flush()
    for prefix <- prefixes(), prefix in repeated, do: name_repeated_keys(prefix)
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

  # The ids and keys of each block, table row, module and table template that has two with one
  # key, and what to call it in the log
  defp repeated_keys(prefix) do
    %{rows: rows} =
      repo().query!("""
      WITH repeated AS (
        SELECT block_id, table_row_id, module_id, table_template_id,
          array_agg(id ORDER BY sequence, id) AS ids, array_agg(key ORDER BY sequence, id) AS keys
        FROM "#{prefix}".content_vars
        WHERE num_nonnulls(block_id, table_row_id, module_id, table_template_id) > 0
        GROUP BY block_id, table_row_id, module_id, table_template_id
        HAVING count(key) > count(DISTINCT key)
      )
      SELECT ids, keys,
        CASE
          WHEN template.id IS NOT NULL THEN format('table template %s (%s)', template.id, template.name)
          WHEN block.module_origin = 'shared' THEN format('library module %s', block.module_id)
          ELSE format('module %s (%s)', module.id, jsonb_path_query_first(module.name, '$.* ? (@ != "")') #>> '{}')
        END
      FROM repeated
      LEFT JOIN "#{prefix}".content_table_rows cells ON cells.id = repeated.table_row_id
      LEFT JOIN "#{prefix}".content_blocks block ON block.id = coalesce(repeated.block_id, cells.block_id)
      LEFT JOIN "#{prefix}".content_modules module ON module.id = coalesce(repeated.module_id, block.module_id)
      LEFT JOIN "#{prefix}".content_table_templates template ON template.id = repeated.table_template_id
      """)

    rows
  end

  defp name_repeated_keys(prefix) do
    renamed =
      for [ids, keys, owner] <- repeated_keys(prefix),
          {id, key} <- renamed(ids, keys),
          do: {id, key, owner}

    if renamed != [] do
      repo().query!(
        """
        UPDATE "#{prefix}".content_vars SET key = renamed.key
        FROM unnest($1::bigint[], $2::text[]) AS renamed(id, key) WHERE content_vars.id = renamed.id
        """,
        [Enum.map(renamed, &elem(&1, 0)), Enum.map(renamed, &elem(&1, 1))]
      )

      owners =
        for {owner, keys} <- renamed |> Enum.group_by(&elem(&1, 2), &elem(&1, 1)) |> Enum.sort(),
            do:
              "\n  #{owner}: #{length(keys)}, now #{keys |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")}"

      Logger.warning(
        "[brando_262] #{prefix}: gave #{length(renamed)} variables a key of their own. " <>
          "Each had the key of another one in its block, table row, module or table template:#{owners}"
      )
    end
  end

  # The same keys as `Brando.EntryDocument` gives those in a stored version
  defp renamed(ids, keys) do
    {renamed, _taken} =
      ids
      |> Enum.zip(keys)
      |> Enum.reverse()
      |> Enum.flat_map_reduce({MapSet.new(), keys}, fn {id, key}, {seen, taken} ->
        if key && key in seen do
          free = free_key(key, taken)
          {[{id, free}], {seen, [free | taken]}}
        else
          {[], {MapSet.put(seen, key), taken}}
        end
      end)

    renamed
  end

  defp free_key(key, taken), do: hd(Enum.map(2..(length(taken) + 2), &"#{key}__#{&1}") -- taken)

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
