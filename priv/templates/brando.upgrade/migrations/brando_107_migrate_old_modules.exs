defmodule Brando.Repo.Migrations.MigrateOldModules do
  use Ecto.Migration
  import Ecto.Query

  def up do
    alter table("content_modules") do
      add :type, :text, default: "liquid"
      add :parent_id, references(:content_modules, on_delete: :delete_all)
      add_if_not_exists :uid, :text
    end

    alter table("content_table_templates") do
      add_if_not_exists :uid, :text
    end

    flush()

    # A module's uid is derived from the site's application and its
    # template's id, and the uids of what is made from it below from the
    # module's uid, so converting the same site again gives the same uids and
    # its exported definitions adopt them
    execute "UPDATE content_modules SET uid = md5(#{app_literal()} || ':module:' || id) WHERE uid IS NULL"

    # Fix sequence — table was renamed from pages_modules/templates but sequence
    # may not have advanced if rows were inserted with explicit IDs
    execute """
      SELECT setval(
        pg_get_serial_sequence('content_modules', 'id'),
        COALESCE((SELECT MAX(id) FROM content_modules), 0) + 1,
        false
      )
    """

    flush()

    ## move entry templates to own module with parent_id reference

    query =
      from(m in "content_modules",
        select: %{
          id: m.id,
          entry_template: m.entry_template,
          name: m.name,
          namespace: m.namespace
        },
        order_by: [desc: m.id]
      )

    entries = Brando.Repo.all(query)
    Enum.map(entries, &extract_entry_template/1)

    alter table("content_modules") do
      remove :entry_template
    end

    flush()

    query =
      from(m in "content_modules",
        select: %{id: m.id, vars: m.vars},
        order_by: [desc: m.id]
      )

    entries = Brando.Repo.all(query)

    for entry <- entries do
      process_vars(:module_id, entry.id, 1, entry.vars)
    end

    alter table("content_modules") do
      remove :vars
    end

    query =
      from(m in "content_modules",
        select: %{id: m.id, uid: m.uid, refs: m.refs},
        where: not is_nil(m.refs),
        order_by: [desc: m.id]
      )

    entries = Brando.Repo.all(query)

    for entry <- entries do
      {table_template_id, new_refs, _} =
        Enum.reduce(entry.refs, {nil, [], %{}}, fn
          %{"data" => %{"type" => "table"}} = ref, {_, refs, seen} ->
            # A second table ref of the same name gets its own uid
            {key, seen} = table_template_key(ref["name"], seen)

            # create a new table template
            table_template = %{
              name: "Table template",
              uid: derived_uid(["table_template", entry.uid, key]),
              inserted_at: DateTime.utc_now(),
              updated_at: DateTime.utc_now(),
              creator_id: 1
            }

            {_, [%{id: table_template_id}]} =
              Brando.Repo.insert_all("content_table_templates", [table_template],
                returning: [:id]
              )

            old_cols = get_in(ref, ["data", "data", "template_row", "cols"])
            process_vars(:table_template_id, table_template_id, 1, old_cols)

            # we don't include this ref.
            {table_template_id, refs, seen}

          ref, {table_template_id, refs, seen} ->
            updated_ref =
              ref
              |> put_in(["id"], Ecto.UUID.generate())
              |> put_in(["data", "uid"], ref_uid(entry.uid, ref))
              |> put_in(["data", "active"], !ref["data"]["hidden"])
              |> pop_in(["data", "hidden"])
              |> elem(1)

            {table_template_id, refs ++ [updated_ref], seen}
        end)

      update_args =
        Keyword.new([
          {:refs, new_refs},
          {:table_template_id, table_template_id}
        ])

      query =
        from(m in "content_modules",
          where: m.id == ^entry.id,
          update: [set: ^update_args]
        )

      Brando.Repo.update_all(query, [])
    end
  end

  def down do
  end

  defp derived_uid(parts) do
    :md5
    |> :crypto.hash(Enum.join([app() | parts], ":"))
    |> Base.encode16(case: :lower)
  end

  # The application the site's repo belongs to: another site converted from
  # rows with the same ids gets other uids
  defp app, do: to_string(repo().config()[:otp_app])

  defp app_literal, do: "'" <> String.replace(app(), "'", "''") <> "'"

  defp ref_uid(module_uid, ref), do: derived_uid(["ref", module_uid, ref["name"]])

  # A ref name read from jsonb holds no NUL, so no name equals a numbered
  # one. A ref without a name joins as an empty one, so the two count alike.
  defp table_template_key(name, seen) do
    name = name || ""
    count = Map.get(seen, name, 0) + 1
    key = if count == 1, do: name, else: "#{name}\0#{count}"
    {key, Map.put(seen, name, count)}
  end

  defp fix_refs(refs, module_uid) do
    Enum.reduce(refs, [], fn
      ref, acc ->
        updated_ref =
          ref
          |> put_in([Access.key("id")], Ecto.UUID.generate())
          |> put_in([Access.key("data"), Access.key("uid")], ref_uid(module_uid, ref))
          |> put_in([Access.key("data"), Access.key("active")], !ref["data"]["hidden"])
          |> pop_in([Access.key("data"), Access.key("hidden")])
          |> elem(1)

        acc ++ List.wrap(updated_ref)
    end)
  end

  defp extract_entry_template(%{entry_template: entry_template} = entry)
       when not is_nil(entry_template) do
    uid = derived_uid(["entry_template", entry.id])

    new_module =
      %{
        type: "liquid",
        uid: uid,
        name: "#{entry.name} [Entry Template]",
        namespace: entry.namespace,
        parent_id: entry.id,
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now(),
        vars: Map.get(entry_template, "vars"),
        refs: Map.get(entry_template, "refs") |> fix_refs(uid),
        class: Map.get(entry_template, "class"),
        code: Map.get(entry_template, "code")
      }

    Brando.Repo.insert_all("content_modules", [new_module])
  end

  defp extract_entry_template(entry), do: entry

  defp process_vars(_, _, _, nil), do: nil
  defp process_vars(_, _, _, []), do: nil

  defp process_vars(fk_name, fk_value, creator_id, vars) do
    for var <- vars do
      base_var = build_var(var, fk_name, fk_value, creator_id)

      new_var =
        case var do
          %{"type" => "color"} ->
            Map.merge(base_var, %{
              value: get_in(var, ["value"]),
              color_picker: get_in(var, ["picker"]),
              color_opacity: get_in(var, ["opacity"]),
              palette_id: get_in(var, ["palette_id"])
            })

          %{"type" => "image"} ->
            Map.merge(base_var, %{
              image_id: get_in(var, ["value_id"])
            })

          %{"type" => "file"} ->
            Map.merge(base_var, %{
              file_id: get_in(var, ["value_id"])
            })

          %{"type" => "boolean"} ->
            Map.merge(base_var, %{
              value_boolean: get_in(var, ["value"])
            })

          %{"type" => "select"} ->
            Map.merge(base_var, %{
              value: get_in(var, ["value"]),
              options: get_in(var, ["options"])
            })

          _ ->
            Map.merge(base_var, %{
              value: text_value(get_in(var, ["value"]))
            })
        end

      new_var =
        Map.merge(new_var, %{
          inserted_at: DateTime.utc_now(),
          updated_at: DateTime.utc_now()
        })

      Brando.Repo.insert_all("content_vars", [new_var])
    end
  end

  # brando_89 kept a datasource's limit as a number until it stored it as
  # text, and `content_vars.value` is text
  defp text_value(value) when is_integer(value) or is_float(value), do: to_string(value)
  defp text_value(value), do: value

  def build_var(var, fk_name, fk_value, creator_id) do
    %{
      type: get_in(var, ["type"]),
      important: get_in(var, ["important"]),
      instructions: get_in(var, ["instructions"]),
      key: get_in(var, ["key"]),
      label: get_in(var, ["label"]),
      placeholder: get_in(var, ["placeholder"]),
      creator_id: creator_id
    }
    |> Map.put(fk_name, fk_value)
  end
end
