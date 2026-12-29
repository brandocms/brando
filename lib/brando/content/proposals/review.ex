defmodule Brando.Content.Proposals.Review do
  use Gettext, backend: Brando.Gettext

  @moduledoc """
  What a reviewer sees of a proposal: one card per destination entry, in the
  order the operations name them, with each change described.

  Everything here is derived from the stored proposal — the same frozen
  operations `apply/3` executes — so the review cannot drift from the result.
  What a change writes is shown whole, with any markup that does more than
  format text; only the names that identify a block are shortened.
  """
  alias Brando.Authorization.Boundary
  alias Brando.Authorization.Engine
  alias Brando.Content

  alias Brando.Content.Proposals.{
    BlockTree,
    CopyBlock,
    CreateEntry,
    CreateTranslation,
    DeleteBlock,
    InsertBlock,
    MoveBlock,
    Proposal,
    SetBlockActive,
    SetBlockDetails,
    SetBlockMedia,
    SetBlockSelection,
    SetBlockTable,
    SetBlockText,
    SetBlockValues,
    SetFields,
    SetRefConfig,
    SyncTranslation,
    Translate
  }

  alias Brando.Content.Proposals.EntryFields
  alias Brando.Content.Proposals.RefConfig
  alias Brando.Content.Var
  alias Brando.Translations
  alias Brando.Type.I18nString

  alias Brando.Content.Transfer.Catalog

  @excerpt 90
  # Around what changed in a long text
  @change_context 40
  # What a card leaves out of a change's text: exactly these tags, with nothing
  # in them. No parser decides it, since what one parser drops another may keep
  # (`Brando.Markdown` reads `<https://…>` as a link). Elements with attributes,
  # links and anything else stay as they are written.
  @any_tag ~r{<[a-zA-Z/!](?:"[^"]*"|'[^']*'|[^'"<>])*>}
  @block_tag ~r{^</?(?:blockquote|br|dd|dl|dt|figcaption|figure|h[1-6]|hr|li|ol|p|pre|table|tbody|td|tfoot|th|thead|tr|ul)\s*/?>$}i
  @inline_tag ~r{^</?(?:abbr|b|cite|code|em|i|kbd|mark|q|s|small|strike|strong|sub|sup|u)\s*>$}i

  @doc "Review cards for `proposal`."
  @spec entries(Proposal.t()) :: [map()]
  def entries(%Proposal{} = proposal) do
    # Each entry named checks the viewer's read access: on one snapshot.
    Engine.with_snapshots(fn ->
      proposal.targets
      |> Enum.sort_by(fn {target, _} -> first_mention(proposal, target) end)
      |> Enum.map(fn {target, value} -> entry(target, value, proposal) end)
    end)
  end

  @doc """
  The key of the first entry, in the review's order, whose page can be
  previewed: what the review page's bare `?preview` opens. `nil` for none.
  """
  @spec preview_key(Proposal.t()) :: String.t() | nil
  def preview_key(%Proposal{} = proposal) do
    sources = Brando.Content.Proposals.sources(proposal.operations)

    proposal.targets
    |> Enum.sort_by(fn {target, _} -> first_mention(proposal, target) end)
    |> Enum.find_value(fn {target, value} ->
      schema = if match?({:new, _}, target), do: value, else: elem(target, 0)

      if target not in sources and Brando.LivePreview.has_live_preview_target(schema),
        do: Proposal.key(target)
    end)
  end

  @doc """
  The review page at `path` opened on the page preview of entry `key`.
  """
  @spec preview_path(String.t(), String.t()) :: String.t()
  def preview_path(path, key), do: path <> "?preview=" <> URI.encode(key, &(URI.char_unreserved?(&1) or &1 == ?:))

  @doc """
  Every `{kind, id}` media reference in the review cards, for batch loading:
  the media a proposal places, and the `context` media that identify the
  blocks it changes, moves or removes.
  """
  @spec media([map()]) :: [{:image | :video, integer()}]
  def media(entries) do
    context =
      for entry <- entries,
          change <- entry.changes,
          %{kind: kind, id: id} <- (change[:context] || []) ++ (change[:replaces] || []),
          do: {kind, id}

    values =
      for entry <- entries,
          %{values: values} <- entry.changes,
          is_list(values),
          %{media: %{kind: kind, id: id}} <- values,
          do: {kind, id}

    context = context ++ values
    entries |> Enum.flat_map(& &1.media) |> Enum.concat(context) |> Enum.uniq()
  end

  defp entry({:new, _ref} = target, schema, proposal) do
    case Brando.Content.Proposals.translation(proposal.operations, target) do
      nil -> new_entry(target, schema, proposal)
      op -> translation(target, schema, op, proposal)
    end
  end

  defp entry({schema, id} = target, entry, proposal) do
    problems = problems(proposal, target) ++ unreadable_version(target, proposal)

    # Not against the entry as it is now, where each change shows on top of its result
    changes =
      if Enum.any?(problems, &(&1.code == :unreadable_baseline)),
        do: [],
        else:
          field_changes(target, entry, proposal) ++
            block_changes(target, entry, proposal) ++
            translate_changes(target, proposal) ++ sync_changes(target, proposal)

    described = Catalog.describe(entry)

    %{
      key: Proposal.key(target),
      target: target,
      # An entry blocks are only copied from is read, not changed.
      action: if(target in Brando.Content.Proposals.sources(proposal.operations), do: :source, else: :update),
      # A translation a translate operation fills in is saved as its form
      # saves it, and is not published by the apply
      translation?: Brando.Content.Proposals.translated?(proposal.operations, target),
      content_type: Brando.Blueprint.get_singular(schema),
      title: described.title,
      url: blank(described.url),
      address: address(schema, id),
      admin_url: admin_url(schema, id),
      status: to_string(Map.get(entry, :status) || ""),
      live?: target in (proposal.effects[:live] || []),
      languages: languages(entry, proposal),
      changes: changes,
      media: media_of(changes),
      highlight: uids_of(changes),
      preview?: Brando.LivePreview.has_live_preview_target(schema),
      preview_targets: preview_targets(schema),
      placeholders: placeholders(target, schema, proposal),
      problems: problems
    }
  end

  # What a translate or a sync would save cannot be shown, nor saved
  defp unreadable_version({schema, id} = target, %{status: status} = proposal) when status in ~w(pending approved) do
    with true <-
           Enum.any?(proposal.operations, &match?(%type{target: ^target} when type in [Translate, SyncTranslation], &1)),
         {:error, _} <- Translations.get_pending_version(schema, id) do
      [%{code: :unreadable_version, message: Translations.unreadable_message(), operation: nil, target: target, key: nil}]
    else
      _ -> []
    end
  end

  defp unreadable_version(_target, _proposal), do: []

  # The copy is made as the proposal is applied, and stays unpublished: its
  # texts are still to translate. Its page is previewed as a copy made and
  # rolled back (`Brando.Content.Proposals.with_translation/5`). Its title
  # is the source's, as the copy keeps it. The source is read as the reviewer
  # may read it.
  defp translation(target, schema, %CreateTranslation{source: {_, id}} = op, proposal) do
    source = Boundary.readable_entry?(schema, id) && Brando.Repo.get(schema, id)
    readable? = !!source
    title = if readable?, do: Catalog.describe(source).title, else: nil

    change = %{
      type: :create_translation,
      language: op.language,
      source: %{title: title, id: id, admin_url: readable? && admin_url(schema, id)},
      operations: [Enum.find_index(proposal.operations, &(&1 == op))]
    }

    changes = [change | translate_changes(target, proposal)]

    %{
      key: Proposal.key(target),
      target: target,
      action: :create,
      translation?: true,
      content_type: Brando.Blueprint.get_singular(schema),
      title: title || op.ref,
      url: nil,
      address: nil,
      admin_url: nil,
      status: "draft",
      live?: false,
      changes: changes,
      media: [],
      highlight: [],
      preview?: Brando.LivePreview.has_live_preview_target(schema),
      preview_targets: preview_targets(schema),
      placeholders: [],
      problems: problems(proposal, target)
    }
  end

  # Each batch a translate operation answers, unit by unit: where the text
  # is, the source's text and its translation, so the reviewer can check one
  # against the other. A unit kept as it is shows the text the translation
  # keeps. Units are placed and labelled from the translation's pending
  # version, which the apply saves. The first batch also says what else that
  # save brings (`pending`), while the proposal can still be applied: the
  # pending version an applied one is read with is a later one, so neither
  # that nor a review's source before is shown for it. The source is read as
  # the reviewer may read it.
  defp translate_changes(target, proposal) do
    ops = for {%Translate{target: ^target} = op, index} <- Enum.with_index(proposal.operations), do: {op, index}

    case ops != [] && translate_context(target, proposal) do
      %{} = context -> translate_batches(ops, context, proposal)
      _ -> []
    end
  end

  defp translate_batches(ops, context, proposal) do
    keys = Enum.flat_map(ops, fn {op, _} -> Map.keys(texts_of(op)) ++ reviewed_of(op) end)
    # Without read on the source, its text is not shown
    described = Translations.Work.describe(context.schema, context.source || context.entry, context.entry, keys)
    pending = Map.update!(context.pending, :open, &length(&1 -- keys))
    open? = proposal.status in ~w(pending approved)
    # The open reviews' texts before are those of the work the proposal
    # answers only while it can still be applied
    previous = if open?, do: context.previous, else: %{}

    for {{op, index}, nth} <- Enum.with_index(ops) do
      %{
        type: :translate,
        language: context.language,
        source_language: context.source_language,
        units: translate_units(op, described, context.source != nil, previous),
        pending: if(nth == 0 and open?, do: pending),
        operations: [index]
      }
    end
  end

  # What a sync_translation takes from the source, as counted when the
  # proposal was prepared, what it leaves in block fields its form does not
  # show (`left`), and, while it can be applied, how many texts its save
  # leaves to translate, a translate beside it answering some.
  defp sync_changes(target, proposal) do
    ops = for {%SyncTranslation{target: ^target} = op, index} <- Enum.with_index(proposal.operations), do: {op, index}
    context = ops != [] && translate_context(target, proposal)
    open = sync_open(context, target, proposal)

    for {op, index} <- ops do
      %{
        type: :sync_translation,
        language: context && to_string(context.language),
        takes: Map.new(~w(links media values left)a, &{&1, Map.get(op.takes || %{}, to_string(&1), 0)}),
        open: open,
        live?: target in (proposal.effects[:live] || []),
        operations: [index]
      }
    end
  end

  # The texts the save leaves to translate, while it can be applied: those a
  # translate on the same translation answers, in the same save, left out
  defp sync_open(%{} = context, target, proposal) when proposal.status in ~w(pending approved) do
    answered =
      for %Translate{target: ^target} = op <- proposal.operations,
          key <- Map.keys(texts_of(op)) ++ reviewed_of(op),
          do: key

    length(context.pending.open -- answered)
  end

  defp sync_open(_context, _target, _proposal), do: nil

  # A review unit whose source's text before the change is known shows it,
  # with the translation's text before the answer (`before`)
  defp translate_units(op, described, source?, previous) do
    texts = texts_of(op)
    reviewed = reviewed_of(op)

    for %{key: key} = unit <- described, Map.has_key?(texts, key) or key in reviewed do
      source_previous = if source?, do: Map.get(previous, key)

      %{
        key: key,
        label: unit.label,
        source_previous: source_previous && readable(source_previous),
        source: if(source?, do: readable(unit.source)),
        before: if(source_previous && Map.has_key?(texts, key), do: readable(unit.current)),
        text: if(Map.has_key?(texts, key), do: readable(texts[key]), else: readable(unit.current)),
        reviewed?: not Map.has_key?(texts, key)
      }
    end
  end

  defp texts_of(%Translate{texts: texts}) when is_map(texts),
    do: for({key, text} <- texts, is_binary(key) and is_binary(text), into: %{}, do: {key, text})

  defp texts_of(_op), do: %{}

  defp reviewed_of(%Translate{reviewed: reviewed}) when is_list(reviewed), do: Enum.filter(reviewed, &is_binary/1)
  defp reviewed_of(_op), do: []

  # The translation the proposal creates is its source's copy: its units are
  # the source's, labelled from it, and every text left unanswered stays in
  # the source's language.
  defp translate_context({:new, _} = target, proposal) do
    with %CreateTranslation{source: {schema, source_id}, language: language} <-
           Brando.Content.Proposals.translation(proposal.operations, target),
         %{} = source <- readable_source(schema, source_id) do
      open = for unit <- Translations.Work.prospective_units(schema, source), unit.answerable, do: unit.key

      %{
        schema: schema,
        source: source,
        entry: source,
        language: language,
        source_language: to_string(source.language),
        previous: %{},
        pending: %{open: open, structure?: false, live?: false}
      }
    else
      _ -> nil
    end
  end

  # An existing translation is saved with its whole pending version: the
  # text work it leaves open, and what its source changed in its structure.
  defp translate_context({schema, id}, _proposal) do
    with %{group_id: group_id, language: language} <- Translations.get_member(schema, id),
         %{entry_id: source_id} <- Enum.find(Translations.list_members(group_id), &(&1.role == :source)),
         {:ok, saved} <- Translations.load_entry(schema, id, with_deleted: true) do
      source = readable_source(schema, source_id)
      # One this release cannot read is refused (`unreadable_version/2`)
      version = with {:error, _} <- Translations.get_pending_version(schema, id), do: nil
      entry = if version, do: Translations.pending_content(version, saved), else: saved

      {open, previous} = open_work(version)

      %{
        schema: schema,
        source: source,
        entry: entry,
        language: language,
        source_language: source && to_string(source.language),
        previous: previous,
        pending: %{
          open: open,
          structure?: version != nil and Translations.structure_changed?(schema, saved, entry),
          live?: Map.get(saved, :status) == :published
        }
      }
    else
      _ -> nil
    end
  end

  # The paths of the version's open work, and the open reviews' source texts before
  defp open_work(version) do
    items = (version && version.work_items) || []

    open =
      for %{resolved_at: nil, kind: kind, path: path} <- items,
          kind in [:translate, :review],
          uniq: true,
          do: path

    previous =
      for %{resolved_at: nil, kind: :review, path: path, source_previous: text} <- items,
          is_binary(text),
          into: %{},
          do: {path, text}

    {open, previous}
  end

  defp readable_source(schema, id) do
    with true <- Boundary.readable_entry?(schema, id),
         {:ok, source} <- Translations.load_entry(schema, id) do
      source
    else
      _ -> nil
    end
  end

  defp new_entry({:new, ref} = target, schema, proposal) do
    %CreateEntry{fields: fields} = Enum.find(proposal.operations, &match?(%CreateEntry{ref: ^ref}, &1))
    fields = Brando.Content.Proposals.new_entry_fields(schema, fields)

    changes = [%{type: :create, fields: fields |> order_fields() |> Enum.map(fn {k, v} -> field_view(schema, k, v) end)}]
    changes = changes ++ block_changes(target, nil, proposal)

    %{
      key: Proposal.key(target),
      target: target,
      action: :create,
      content_type: Brando.Blueprint.get_singular(schema),
      title: fields["title"] || fields["name"] || ref,
      url: nil,
      address: nil,
      admin_url: nil,
      status: "draft",
      live?: false,
      changes: changes,
      media: media_of(changes),
      highlight: uids_of(changes),
      preview?: Brando.LivePreview.has_live_preview_target(schema),
      preview_targets: preview_targets(schema),
      placeholders: placeholders(target, schema, proposal),
      problems: problems(proposal, target)
    }
  end

  @doc """
  Where entry `id` of `schema` is on the site now: `url`, its public address
  with the site's host, as its canonical link gives it and in the entry's own
  language (`nil` when it has no page of its own), and whether it is
  `published?`. `nil` when the entry is gone.

  It is read from the saved entry, not the proposal's baseline: after apply,
  the card links to the page as it is.
  """
  @spec address(module(), integer()) :: %{url: String.t() | nil, published?: boolean()} | nil
  def address(schema, id) do
    case Brando.Repo.get(schema, id) do
      nil ->
        nil

      entry ->
        preloads =
          if function_exported?(schema, :__absolute_url_preloads__, 0),
            do: schema.__absolute_url_preloads__(),
            else: []

        entry = Brando.Repo.preload(entry, preloads)
        %{url: Brando.Blueprint.URL.resolve(entry, :with_host), published?: published?(entry)}
    end
  rescue
    _ -> nil
  end

  # An entry without a status is always public.
  defp published?(entry) do
    if Brando.Blueprint.publication_status?(entry.__struct__), do: Map.get(entry, :status) == :published, else: true
  end

  @placeholder ~r/\[\[(.+?)\]\]/s

  @doc "The `[[…]]` placeholders in `text`: what the editor is asked to fill in."
  @spec placeholders_in(term()) :: [String.t()]
  def placeholders_in(text) when is_binary(text),
    do: for([_, inner] <- Regex.scan(@placeholder, text), do: inner |> strip_tags() |> String.trim())

  def placeholders_in({:link, _target, %{text: text}}), do: placeholders_in(text)
  def placeholders_in(_), do: []

  defp strip_tags(html), do: String.replace(html, ~r/<[^>]*>/, "")

  # Facts the assistant could not know, left as `[[…]]` for the editor: where
  # each is, and what it asks for.
  defp placeholders(target, schema, proposal) do
    Enum.flat_map(proposal.operations, fn
      %CreateEntry{fields: fields} = op when target == {:new, op.ref} -> field_placeholders(schema, fields)
      %SetFields{target: ^target, fields: fields} -> field_placeholders(schema, fields)
      %InsertBlock{target: ^target} = op -> block_placeholders(module_label(op.module), op.texts, op.values)
      %SetBlockText{target: ^target} = op -> block_placeholders(nil, %{op.ref => op.text}, %{})
      %SetBlockValues{target: ^target} = op -> block_placeholders(nil, %{}, op.values)
      _ -> []
    end)
  end

  defp field_placeholders(schema, fields),
    do: for({name, value} <- fields, text <- placeholders_in(value), do: %{where: label_for(schema, name), text: text})

  defp block_placeholders(module, texts, values) do
    for {name, value} <- Enum.concat(texts, values), text <- placeholders_in(value) do
      %{where: Enum.join(Enum.reject([module, Brando.Content.Transfer.Labels.field(name)], &is_nil/1), " · "), text: text}
    end
  end

  # The entry's other language versions, and what the proposal does to them:
  # synchronized ones follow when it is applied; others change only if the
  # proposal changes them too.
  defp languages(entry, proposal) do
    {role, versions} = Brando.Content.Proposals.Languages.versions(entry)
    targets = Map.keys(proposal.targets)

    for version <- versions do
      schema = entry.__struct__
      changed? = {schema, version.id} in targets

      state =
        cond do
          changed? -> :changed
          role == :source and version.synchronized -> :follows
          true -> :unchanged
        end

      %{language: version.language, title: version.title, state: state}
    end
  end

  defp field_changes(target, entry, proposal) do
    fields =
      for %SetFields{target: ^target, fields: fields} <- proposal.operations,
          {name, value} <- fields,
          do: field_change(entry, name, value)

    indices = for {%SetFields{target: ^target}, index} <- Enum.with_index(proposal.operations), do: index
    if fields == [], do: [], else: [%{type: :fields, fields: fields, operations: indices}]
  end

  defp block_changes(target, entry, proposal) do
    orders = orders(target, entry, proposal)

    proposal.operations
    |> Enum.with_index()
    |> Enum.flat_map(fn
      # Moves are shown as the order they produce, once per list of siblings,
      # where the first move into that list is.
      # A copy to another entry shows in that entry's order, and as a note here.
      {%CopyBlock{target: ^target, to_target: to} = op, index} when not is_nil(to) ->
        [Map.put(copy_out(op, entry, proposal), :operations, [index])]

      {%CopyBlock{to_target: ^target}, index} ->
        Map.get(orders, index, [])

      {%{__struct__: kind, target: ^target}, index} when kind in [MoveBlock, CopyBlock] ->
        Map.get(orders, index, [])

      # Each change names the operations it comes from, so the reviewer can
      # leave it out. A new order is all or nothing: it has no operations.
      {op, index} ->
        op |> block_change(target, entry, proposal) |> Enum.map(&Map.put(&1, :operations, [index]))
    end)
  end

  defp block_change(%InsertBlock{target: target} = op, target, entry, proposal) do
    module = fetch_module(op.module)

    [
      %{
        type: :insert_block,
        uid: op.uid,
        field: op.field,
        module: module && label(module.name),
        # In a new entry the order of the cards is the order of the page.
        placement:
          if(is_nil(entry) and is_nil(op.parent) and op.placement == :append,
            do: nil,
            else: placement(op.placement, op.parent, entry, op.field, proposal)
          ),
        values: Enum.map(op.values, &value_view(&1, nil, op.uid, proposal)),
        texts: Enum.map(op.texts, fn {ref, text} -> %{ref: ref, text: readable(text)} end),
        media: Enum.flat_map(op.media, fn {ref, asset} -> media_items(ref, asset) end),
        settings:
          for {ref, config} <- op.configs,
              {key, value} <- config,
              !default_setting?(module, ref, op.media[ref], key, value) do
            %{ref: ref, name: key, before: nil, value: whole(value)}
          end
      }
    ]
  end

  defp block_change(%SetBlockMedia{target: target} = op, target, entry, proposal) do
    [
      %{
        type: :block_media,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        ref: to_string(op.ref),
        media: media_items(to_string(op.ref), op.asset),
        replaces: entry |> saved_block(op.field, op.block_uid) |> ref_media(to_string(op.ref))
      }
    ]
  end

  defp block_change(%SetRefConfig{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)
    ref = saved && Enum.find(saved.refs, &(&1.name == op.ref))

    [
      %{
        type: :ref_config,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        ref: op.ref,
        settings:
          for {key, before, value} <- RefConfig.diff(ref, op.config) do
            %{name: key, before: whole(before), value: whole(value)}
          end,
        context: block_media(saved)
      }
    ]
  end

  defp block_change(%SetBlockDetails{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)

    [
      %{
        type: :block_details,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        settings:
          for {key, value} <- [anchor: op.anchor, description: op.description], not is_nil(value) do
            %{name: to_string(key), before: saved && Map.get(saved, key), value: value}
          end
      }
    ]
  end

  defp block_change(%SetBlockText{target: target} = op, target, entry, proposal) do
    {before, text} = text_change(saved_text(entry, op.field, op.block_uid, op.ref), op.text)

    [
      %{
        type: :block_text,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        ref: to_string(op.ref),
        before: before,
        text: text
      }
    ]
  end

  defp block_change(%SetBlockActive{target: target} = op, target, entry, proposal) do
    [
      %{
        type: :block_active,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        ref: op.ref,
        active: op.active,
        context: block_media(saved_block(entry, op.field, op.block_uid))
      }
    ]
  end

  defp block_change(%SetBlockValues{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)

    [
      %{
        type: :block_values,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        values: Enum.map(op.values, &value_view(&1, saved, op.block_uid, proposal)),
        context: block_media(saved)
      }
    ]
  end

  defp block_change(%DeleteBlock{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)

    [
      %{
        type: :delete_block,
        uid: nil,
        block: block_label(entry, op.field, op.block_uid, proposal),
        children: descendants(saved),
        context: block_media(saved)
      }
    ]
  end

  defp block_change(%SetBlockTable{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)

    [
      %{
        type: :block_table,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        before: saved && length(saved.table_rows || []),
        rows:
          Enum.map(op.rows, fn row ->
            row |> Enum.sort() |> Enum.map_join(" · ", fn {_key, value} -> to_string(option(nil, value) || "") end)
          end)
      }
    ]
  end

  defp block_change(%SetBlockSelection{target: target} = op, target, entry, proposal) do
    saved = saved_block(entry, op.field, op.block_uid)
    titles = identifier_titles(op.identifiers)

    [
      %{
        type: :block_selection,
        uid: op.block_uid,
        block: block_label(entry, op.field, op.block_uid, proposal),
        before: saved && saved_selection(saved.block_identifiers || []),
        entries: Enum.map(op.identifiers, &Map.get(titles, &1, "##{&1}"))
      }
    ]
  end

  defp block_change(_op, _target, _entry, _proposal), do: []

  # A setting a new block gets anyway, from its module, is not a change.
  defp default_setting?(nil, _ref, _asset, _key, _value), do: false

  defp default_setting?(module, ref, asset, key, value) do
    data =
      case Enum.find(List.wrap(module.refs), &(&1.name == ref)) do
        %{data: %{type: "media", data: data}} ->
          case asset do
            {:video, _} -> data.template_video
            {:file, _} -> data.template_file
            _ -> data.template_picture
          end

        %{data: %{data: data}} ->
          data

        _ ->
          nil
      end

    is_map(data) and to_string(Map.get(data, String.to_existing_atom(key))) == to_string(value)
  rescue
    _ -> false
  end

  defp saved_selection(block_identifiers) do
    readable =
      Boundary.readable_entries(for %{identifier: %{schema: schema, entry_id: id}} <- block_identifiers, do: {schema, id})

    Enum.map(block_identifiers, fn
      %{identifier: %{schema: schema, entry_id: id} = identifier} = bi ->
        (MapSet.member?(readable, {schema, id}) && Content.Identifier.title_text(identifier)) || "##{bi.identifier_id}"

      bi ->
        "##{bi.identifier_id}"
    end)
  end

  defp identifier_titles(ids) do
    case Content.list_identifiers(ids) do
      {:ok, identifiers} -> Map.new(identifiers, &{&1.id, Content.Identifier.title_text(&1)})
      _ -> %{}
    end
  end

  # The order cards of `target`, keyed by the index of the first move into
  # each list of siblings. The operations are replayed on the saved field, so
  # a card shows the final order, with what is new and what moved.
  defp orders(target, entry, proposal) do
    ops =
      proposal.operations
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%CopyBlock{to_target: ^target} = op, index} -> [{op.to_field, {{:copy_in, op, proposal}, index}}]
        {%CopyBlock{to_target: to}, _} when not is_nil(to) -> []
        {op, index} -> if Map.get(op, :target) == target, do: [{Map.get(op, :field), {op, index}}], else: []
      end)

    ops
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn
      {nil, _} -> []
      {field, ops} -> field_orders(field, ops, entry, proposal)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp field_orders(field, ops, entry, proposal) do
    tree = if entry, do: entry |> Map.get(:"entry_#{field}", []) |> BlockTree.from_saved(), else: %BlockTree{}

    {tree, firsts, moved} = Enum.reduce(ops, {tree, %{}, MapSet.new()}, &replay/2)

    for {parent, index} <- Enum.sort_by(firsts, &elem(&1, 1)) do
      items = Enum.map(BlockTree.children(tree, parent), &order_item(&1, entry, field, moved, proposal))

      {index,
       %{
         type: :order,
         uid: nil,
         uids: MapSet.to_list(moved),
         parent: parent && block_label(entry, field, parent, proposal),
         items: items,
         context: Enum.flat_map(items, & &1.media)
       }}
    end
  end

  # Replay one operation on the review's tree. `firsts` maps each list of
  # siblings a move touches to the first move's index; a block that changes
  # parent changes both lists.
  defp replay({%MoveBlock{} = op, index}, {tree, firsts, moved} = acc) do
    case BlockTree.fetch(tree, op.block_uid) do
      %{parent: from} ->
        to = move_parent(op.placement, from, tree)
        firsts = firsts |> Map.put_new(from, index) |> Map.put_new(to, index)
        {BlockTree.move(tree, op.block_uid, to, op.placement), firsts, MapSet.put(moved, op.block_uid)}

      nil ->
        acc
    end
  end

  # A copy is new in the list it joins.
  defp replay({%CopyBlock{} = op, index}, {tree, firsts, moved} = acc) do
    case BlockTree.fetch(tree, op.block_uid) do
      %{parent: from} ->
        to = if op.placement == :append, do: from, else: move_parent(op.placement, from, tree)
        {BlockTree.copy(tree, op.block_uid, op.uid, to, op.placement), Map.put_new(firsts, to, index), moved}

      nil ->
        acc
    end
  end

  defp replay({{:copy_in, op, proposal}, index}, {tree, firsts, moved} = acc) do
    source = proposal.targets |> Map.get(op.target) |> saved_tree(op.field)
    to = move_parent(op.placement, nil, tree)

    if BlockTree.fetch(source, op.block_uid),
      do:
        {BlockTree.copy_from(source, tree, op.block_uid, op.uid, to, op.placement), Map.put_new(firsts, to, index), moved},
      else: acc
  end

  defp replay({%DeleteBlock{} = op, _index}, {tree, firsts, moved} = acc) do
    if BlockTree.fetch(tree, op.block_uid), do: {BlockTree.delete(tree, op.block_uid), firsts, moved}, else: acc
  end

  defp replay({%InsertBlock{} = op, _index}, {tree, firsts, moved}) do
    node = %{uid: op.uid, parent: op.parent, type: :module, module: op.module, multi: false, slot_module_set: nil}
    {BlockTree.put(tree, node, op.parent, op.placement), firsts, moved}
  end

  defp replay(_op, acc), do: acc

  defp saved_tree(%{} = entry, field), do: entry |> Map.get(:"entry_#{field}", []) |> BlockTree.from_saved()
  defp saved_tree(_new, _field), do: %BlockTree{}

  defp copy_out(op, entry, proposal) do
    destination =
      case Map.get(proposal.targets, op.to_target) do
        %{} = other -> Catalog.describe(other).title
        _ -> dgettext("content_proposals", "the new entry")
      end

    %{
      type: :copy_out,
      uid: nil,
      block: block_label(entry, op.field, op.block_uid, proposal),
      destination: destination,
      context: block_media(saved_block(entry, op.field, op.block_uid))
    }
  end

  defp move_parent(:append, from, _tree), do: from
  defp move_parent({:into, parent}, _from, _tree), do: parent

  defp move_parent({_side, anchor}, from, tree) do
    case BlockTree.fetch(tree, anchor) do
      %{parent: parent} -> parent
      nil -> from
    end
  end

  defp order_item(uid, entry, field, moved, proposal) do
    # A copy shows its original.
    copy = Enum.find(proposal.operations, &match?(%CopyBlock{uid: ^uid}, &1))

    saved =
      case copy do
        %CopyBlock{to_target: to} when not is_nil(to) ->
          proposal.targets |> Map.get(copy.target) |> saved_block(copy.field, copy.block_uid)

        _ ->
          saved_block(entry, field, original(copy, uid))
      end

    inserted = Enum.find(proposal.operations, &match?(%InsertBlock{uid: ^uid}, &1))

    %{
      uid: uid,
      name: item_name(saved, inserted),
      excerpt: saved && saved |> describe() |> brief(),
      new?: is_nil(saved) or not is_nil(copy),
      copy?: not is_nil(copy),
      moved?: MapSet.member?(moved, uid),
      media: proposed_media(uid, proposal) || block_media(saved),
      values:
        select_values(if(saved, do: saved.vars, else: inserted_vars(inserted)), proposed_values(uid, inserted, proposal))
    }
  end

  # The media a block will show: the last media the proposal gives it.
  defp proposed_media(uid, proposal) do
    case proposal.operations |> Enum.filter(&match?(%SetBlockMedia{block_uid: ^uid}, &1)) |> List.last() do
      nil -> nil
      op -> op.ref |> to_string() |> media_items(op.asset) |> Enum.take(1)
    end
  end

  defp original(nil, uid), do: uid
  defp original(%CopyBlock{block_uid: original}, _uid), do: original

  defp item_name(nil, nil), do: nil
  defp item_name(nil, inserted), do: module_label(inserted.module)
  defp item_name(saved, _inserted), do: block_name(saved)

  defp select_values(vars, set) do
    for %{type: :select} = var <- vars || [] do
      value = Map.get(set, var.key, var.value)

      %{
        label: I18nString.localized(var.label) || var.key,
        value: option(var, value),
        changed?: Map.has_key?(set, var.key)
      }
    end
  end

  # The values the proposal gives a block: an insert's, then later settings.
  defp proposed_values(uid, inserted, proposal) do
    for %SetBlockValues{block_uid: ^uid, values: values} <- proposal.operations,
        reduce: (inserted && inserted.values) || %{},
        do: (acc -> Map.merge(acc, values))
  end

  defp inserted_vars(nil), do: []

  defp inserted_vars(%InsertBlock{module: module}) do
    case fetch_module(module) do
      %{vars: vars} -> vars
      _ -> []
    end
  end

  # What a saved ref shows now.
  defp ref_media(nil, _name), do: []

  defp ref_media(block, name) do
    case Enum.find(block.refs, &(&1.name == name)) do
      nil -> []
      ref -> ref |> ref_items() |> Enum.map(fn {kind, id} -> %{ref: name, kind: kind, id: id} end)
    end
  end

  defp ref_items(%{gallery: %{gallery_objects: [_ | _] = objects}}),
    do: Enum.map(objects, &if(&1.video_id, do: {:video, &1.video_id}, else: {:image, &1.image_id}))

  defp ref_items(ref), do: for(kind <- [:image, :video, :file], id = Map.get(ref, :"#{kind}_id"), do: {kind, id})

  # Media as the review shows it: a gallery item by item.
  defp media_items(ref, {:gallery, items}), do: Enum.map(items, fn {kind, id} -> %{ref: ref, kind: kind, id: id} end)
  defp media_items(ref, {kind, id}), do: [%{ref: ref, kind: kind, id: id}]

  defp brief(nil), do: nil
  defp brief(text) when byte_size(text) > 48, do: String.slice(text, 0, 48) <> "…"
  defp brief(text), do: text

  # Where a new block goes, relative to a neighbour the editor recognises.
  defp placement(:append, parent, entry, field, proposal) when is_binary(parent) do
    anchor =
      case saved_block(entry, field, parent) do
        %{children: [_ | _] = children} -> block_anchor(Enum.max_by(children, & &1.sequence))
        _ -> nil
      end

    %{
      position: :end,
      anchor: anchor,
      text: dgettext("content_proposals", "At the end of %{block}", block: block_label(entry, field, parent, proposal))
    }
  end

  defp placement(:append, nil, entry, field, _proposal) do
    anchor =
      case entry && Map.get(entry, :"entry_#{field}", []) do
        [_ | _] = joins -> block_anchor(Enum.max_by(joins, & &1.block.sequence).block)
        _ -> nil
      end

    %{position: :end, anchor: anchor, text: dgettext("content_proposals", "At the end")}
  end

  defp placement({side, uid}, _parent, entry, field, proposal) do
    label = block_label(entry, field, uid, proposal)

    text =
      if side == :before,
        do: dgettext("content_proposals", "Before %{block}", block: label),
        else: dgettext("content_proposals", "After %{block}", block: label)

    anchor =
      case saved_block(entry, field, uid) do
        nil -> %{module: label, excerpt: nil}
        block -> block_anchor(block)
      end

    %{position: side, anchor: anchor, text: text}
  end

  defp block_anchor(block) do
    %{
      module:
        (block.module_id && module_label({block.module_origin || :local, block.module_id})) ||
          dgettext("content_proposals", "Block"),
      excerpt: describe(block)
    }
  end

  # A saved block is named by its module and the start of its text; a block
  # the proposal inserts, by its module.
  defp block_label(entry, field, uid, proposal) do
    case find_saved(entry, field, uid) do
      nil ->
        case Enum.find(proposal.operations, &match?(%InsertBlock{uid: ^uid}, &1)) do
          %InsertBlock{module: module} ->
            dgettext("content_proposals", "the new %{module} block", module: module_label(module))

          nil ->
            dgettext("content_proposals", "a block")
        end

      {block, parent, index} ->
        name = "“#{block_name(block)}”"
        text = describe(block)

        position =
          parent &&
            dgettext("content_proposals", "%{position} of %{count} in “%{parent}”",
              position: index + 1,
              count: length(parent.children),
              parent: block_name(parent)
            )

        text = if text == block_name(block), do: nil, else: text
        Enum.join(Enum.reject([name, position, text], &(&1 in [nil, ""])), " · ")
    end
  end

  # What a block is about: the entry a link variable points to, if the viewer
  # may read it — a project block names its project — or else the start of its
  # text, or of its first text variable (a team member block holds only a name
  # and a role).
  defp describe(block) do
    Enum.find_value(block.vars || [], fn
      %{type: :link, link_type: :identifier, identifier: %{title: title} = identifier}
      when is_binary(title) and title != "" ->
        if Boundary.readable_entry?(identifier.schema, identifier.entry_id),
          do: Content.Identifier.title_text(identifier)

      _ ->
        nil
    end) ||
      block.refs |> Enum.find_value(&text_of/1) |> excerpt() ||
      Enum.find_value(block.vars || [], fn
        %{type: type, value: value} when type in [:string, :text] and is_binary(value) and value != "" -> excerpt(value)
        _ -> nil
      end)
  end

  defp block_name(block) do
    (block.module_id && module_label({block.module_origin || :local, block.module_id})) ||
      dgettext("content_proposals", "Block")
  end

  defp find_saved(nil, _field, _uid), do: nil
  defp find_saved(entry, field, uid), do: entry |> Map.get(:"entry_#{field}", []) |> BlockTree.find_saved(uid)

  defp saved_block(entry, field, uid) do
    case find_saved(entry, field, uid) do
      {block, _parent, _index} -> block
      nil -> nil
    end
  end

  # A setting as the editor knows it: the variable's label, and the option
  # label of a select next to its value, with the saved value before it.
  defp value_view({key, value}, saved, uid, proposal) do
    var = saved && Enum.find(saved.vars, &(&1.key == key))
    var = var || module_var(uid, key, proposal)

    %{
      name: key,
      label: var && I18nString.localized(var.label),
      before: saved && var && saved_value(var),
      value: option(var, value),
      media: media_value(value)
    }
  end

  defp saved_value(%{type: :link} = var),
    do: link_view(saved_link_target(var), var.link_text, if(var.link_target_blank, do: true))

  defp saved_value(%{type: :boolean} = var), do: var.value_boolean

  defp saved_value(%{type: type}) when type in [:image, :video], do: nil
  defp saved_value(var), do: option(var, var.value)

  # As the page renders it (`Var.link_target/1`): an entry by its title, an
  # address as it is.
  defp saved_link_target(var) do
    case {Var.link_target(var), var.identifier} do
      {{:identifier, _}, %{title: title} = identifier} when is_binary(title) ->
        if Boundary.readable_entry?(identifier.schema, identifier.entry_id),
          do: Content.Identifier.title_text(identifier),
          else: "##{identifier.entry_id}"

      {url, _} when is_binary(url) ->
        url

      _ ->
        nil
    end
  end

  # Where a link points, the text it shows and whether it opens a new tab.
  defp link_view(target, text, new_tab) do
    [
      target,
      case text do
        nil -> nil
        "" -> dgettext("content_proposals", "default link text")
        text -> "“#{text}”"
      end,
      new_tab && dgettext("content_proposals", "opens in a new tab"),
      new_tab == false && dgettext("content_proposals", "opens in the same tab")
    ]
    |> Enum.reject(&(&1 in [nil, false, ""]))
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end

  defp media_value({kind, id}) when kind in [:image, :video], do: %{kind: kind, id: id}
  defp media_value({:gallery, [{kind, id} | _]}), do: %{kind: kind, id: id}
  defp media_value(_), do: nil

  defp module_var(uid, key, proposal) do
    with %InsertBlock{module: module} <- Enum.find(proposal.operations, &match?(%InsertBlock{uid: ^uid}, &1)),
         %{vars: vars} <- fetch_module(module) do
      Enum.find(vars || [], &(&1.key == key))
    else
      _ -> nil
    end
  end

  defp option(%{type: :select, options: options}, value) when is_binary(value) do
    case Enum.find(options || [], &(&1.value == value)) do
      %{label: label} -> option_label(I18nString.localized(label), value)
      _ -> value
    end
  end

  defp option(%{type: :link}, nil), do: dgettext("content_proposals", "no link")

  defp option(var, {:link, :none, opts}), do: link_view(option(var, nil), opts[:text], opts[:new_tab])

  defp option(var, {:link, target, opts}),
    do: link_view(target && option(var, target), opts[:text], opts[:new_tab])

  defp option(_var, {:entry, schema, id}) do
    with true <- Boundary.readable_entry?(schema, id),
         {:ok, %{title: title} = identifier} when is_binary(title) <- Content.get_identifier(schema, %{id: id}) do
      Content.Identifier.title_text(identifier)
    else
      _ -> "##{id}"
    end
  end

  defp option(_var, {kind, _id}) when kind in [:image, :video], do: nil
  defp option(_var, {:file, id}), do: dgettext("content_proposals", "File #%{id}", id: id)

  defp option(_var, {:gallery, items}),
    do: dngettext("content_proposals", "%{count} item", "%{count} items", length(items))

  defp option(_var, value), do: whole(value)

  defp option_label(nil, value), do: value

  # "40%" says what "40" means; "Half (50)" needs the value beside it.
  defp option_label(text, value) do
    if String.contains?(text, value), do: text, else: "#{text} (#{value})"
  end

  defp descendants(nil), do: 0
  defp descendants(block), do: Enum.reduce(block.children || [], 0, &(&2 + 1 + descendants(&1)))

  # The first image or video of a block, shown so the reviewer recognises it.
  defp block_media(nil), do: []

  defp block_media(block) do
    block.refs
    |> Enum.find_value(fn ref ->
      Enum.find_value([:image, :video], fn kind ->
        id = Map.get(ref, :"#{kind}_id")
        id && %{ref: ref.name, kind: kind, id: id}
      end)
    end)
    |> List.wrap()
  end

  defp saved_text(entry, field, uid, ref) do
    with %{refs: refs} <- saved_block(entry, field, uid),
         %{} = ref <- Enum.find(refs, &(&1.name == to_string(ref))) do
      text_of(ref)
    end
  end

  defp text_of(%{data: %{type: type, data: %{text: text}}}) when type in ["text", "header"] and is_binary(text),
    do: text

  defp text_of(_), do: nil

  # Named preview targets, for content types with more than one view.
  defp preview_targets(schema) do
    for target <- Brando.LivePreview.get_targets(schema) do
      {to_string(target.name), target.label || Brando.Utils.humanize(to_string(target.name))}
    end
  end

  # The blocks a page preview outlines: inserted blocks and changed ones.
  defp uids_of(changes),
    do: changes |> Enum.flat_map(&[Map.get(&1, :uid) | Map.get(&1, :uids, [])]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

  defp media_of(changes) do
    fields = for %{fields: fields} <- changes, %{media: %{kind: kind, id: id}} <- fields, do: {kind, id}
    blocks = for %{media: media} <- changes, is_list(media), %{kind: kind, id: id} <- media, do: {kind, id}
    Enum.uniq(fields ++ blocks)
  end

  defp problems(proposal, target) do
    key = Proposal.key(target)

    Enum.filter(proposal.problems, fn problem ->
      problem_target = problem[:target]

      (problem_target && (problem_target == target or problem_target == key)) ||
        (is_integer(problem[:operation]) && operation_target(Enum.at(proposal.operations, problem.operation)) == target)
    end)
  end

  defp operation_target(%CreateTranslation{ref: ref}), do: {:new, ref}
  defp operation_target(op), do: Map.get(op, :target)

  # A text field's change shows what differs in it, like a block's text. A
  # field that is not rich text holds what it says: `<b>` in one is on the page
  # as those three characters.
  defp field_change(entry, name, value) do
    schema = entry.__struct__
    view = field_view(schema, name, value)
    saved = current(entry, name)

    if is_binary(value) and is_binary(saved) and is_nil(view.media) and name not in ~w(status language) do
      reader = if rich_text?(schema, name), do: &readable/1, else: &collapse/1
      {before, value} = text_change(saved, value, reader)
      view |> Map.put(:value, value) |> Map.put(:before, before)
    else
      Map.put(view, :before, saved_value(entry, name))
    end
  end

  defp rich_text?(schema, name) do
    function_exported?(schema, :__rich_text_fields__, 0) and
      to_string(name) in Enum.map(schema.__rich_text_fields__(), &to_string/1)
  end

  # Fields in the order an editor reads them: title first, then the rest.
  defp order_fields(fields) do
    Enum.sort_by(fields, fn {name, _} ->
      {Enum.find_index(~w(title name slug uri language), &(&1 == name)) || 99, name}
    end)
  end

  # A field as the editor knows it: its label, and its value as text or as
  # media. Asset ids show the asset; related ids the record's title.
  defp field_view(schema, name, value) do
    case asset_kind(schema, name) do
      nil -> %{name: label_for(schema, name), value: display(schema, name, value), media: nil}
      kind -> %{name: label_for(schema, name), value: nil, media: media_ref(kind, value)}
    end
  end

  defp label_for(schema, name), do: Brando.Content.Transfer.Labels.field(schema, name)

  defp asset_kind(schema, name) do
    Enum.find_value(Brando.Blueprint.Assets.__assets__(schema), fn
      %{name: asset, type: type} when type in [:image, :video] -> if "#{asset}_id" == name, do: type
      _ -> nil
    end)
  rescue
    _ -> nil
  end

  defp media_ref(kind, {kind, id}), do: media_ref(kind, id)
  defp media_ref(kind, id) when is_integer(id), do: %{kind: kind, id: id}
  defp media_ref(_, _), do: nil

  defp display(_schema, "status", value) when is_binary(value) or (is_atom(value) and not is_nil(value)) do
    case to_string(value) do
      "published" -> dgettext("content_proposals", "Published")
      "draft" -> dgettext("content_proposals", "Draft")
      "disabled" -> dgettext("content_proposals", "Deactivated")
      "pending" -> dgettext("content_proposals", "Pending")
      other -> other
    end
  end

  defp display(_schema, "language", value) when is_binary(value) or (is_atom(value) and not is_nil(value)) do
    code = to_string(value)

    case Enum.find(Brando.config(:languages) || [], &(to_string(&1[:value]) == code)) do
      nil -> code
      language -> Brando.Content.Transfer.Labels.language(code, language[:text])
    end
  end

  defp display(schema, name, id) when is_integer(id) do
    with true <- String.ends_with?(name, "_id"),
         relation = String.to_existing_atom(String.replace_suffix(name, "_id", "")),
         %{related: related} <- schema.__schema__(:association, relation),
         true <- Boundary.readable_entry?(related, id),
         %{} = record <- Brando.Repo.get(related, id) do
      Map.get(record, :title) || Map.get(record, :name) || "##{id}"
    else
      _ -> id
    end
  rescue
    _ -> id
  end

  defp display(schema, name, value) when is_list(value), do: EntryFields.display(schema, name, value) || whole(value)

  defp display(schema, name, value) when is_binary(value) do
    if rich_text?(schema, name), do: readable(value), else: collapse(value)
  end

  defp display(_schema, _name, value), do: whole(value)

  defp first_mention(proposal, target) do
    Enum.find_index(proposal.operations, fn
      %type{ref: ref} when type in [CreateEntry, CreateTranslation] -> {:new, ref} == target
      %CopyBlock{to_target: to} = op when not is_nil(to) -> target in [op.target, to]
      op -> Map.get(op, :target) == target
    end) || 0
  end

  # A saved field as the reviewer reads it; a list by its titles.
  defp saved_value(entry, name) do
    if Map.has_key?(EntryFields.lists(entry.__struct__), name),
      do: entry |> EntryFields.preload([name]) |> EntryFields.current(name),
      else: display(entry.__struct__, name, current(entry, name))
  end

  defp current(entry, name) do
    Map.get(entry, String.to_existing_atom(name))
  rescue
    ArgumentError -> nil
  end

  defp admin_url(schema, id) do
    schema.__admin_route__(:update, [id])
  rescue
    _ -> nil
  end

  defp module_label(reference) do
    case fetch_module(reference) do
      nil -> nil
      module -> label(module.name)
    end
  end

  defp fetch_module(reference) do
    {origin, id} = Content.SharedLibrary.reference(reference)
    Content.fetch_module(id, origin)
  rescue
    _ -> nil
  end

  # Module names in the admin's language, falling back to English.
  defp label(%{} = map),
    do: map[Gettext.get_locale(Brando.Gettext)] || map["en"] || map |> Map.values() |> List.first()

  defp label(value), do: value

  defp excerpt(nil), do: nil

  defp excerpt(text) do
    text |> HtmlSanitizeEx.strip_tags() |> collapse() |> shorten()
  end

  defp shorten(value) when is_binary(value) and byte_size(value) > @excerpt, do: String.slice(value, 0, @excerpt) <> "…"
  defp shorten(value), do: whole(value)

  defp whole(value) when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp whole({:new, ref}), do: dgettext("content_proposals", "the new entry %{ref}", ref: ref)
  defp whole(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  # Text as a reviewer reads what it says and does: all of it, as written,
  # without plain formatting.
  defp readable(nil), do: nil

  defp readable(text) when is_binary(text) do
    @any_tag
    |> Regex.replace(text, fn tag ->
      cond do
        tag =~ @block_tag -> " "
        tag =~ @inline_tag -> ""
        true -> tag
      end
    end)
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&nbsp;", " ")
    |> String.replace("&amp;", "&")
    |> collapse()
  end

  defp readable(text), do: whole(text)

  defp collapse(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()

  # The saved and proposed text as the card shows them. Text that reads the
  # same but differs shows its source, its line breaks marked, and long text
  # only what differs, with some context, so a change cannot hide in either.
  defp text_change(saved, proposed, reader \\ &readable/1) do
    case {saved && reader.(saved), reader.(proposed)} do
      {same, same} when is_binary(same) and saved != proposed -> narrow(source(saved), source(proposed))
      {before, text} -> narrow(before, text)
    end
  end

  defp source(text), do: String.replace(text, "\n", "↵ ")

  # Nothing differs, as on a card reopened after applying: the text is all
  # there is to show.
  defp narrow(same, same), do: {nil, same}

  defp narrow(before, text) when is_binary(before) and is_binary(text) do
    if String.length(before) <= @excerpt and String.length(text) <= @excerpt do
      {before, text}
    else
      a = String.graphemes(before)
      b = String.graphemes(text)
      prefix = common(a, b, 0)
      suffix = common(a |> Enum.drop(prefix) |> Enum.reverse(), b |> Enum.drop(prefix) |> Enum.reverse(), 0)
      {window(a, prefix, suffix), window(b, prefix, suffix)}
    end
  end

  defp narrow(before, text), do: {before, text}

  defp common([same | a], [same | b], count), do: common(a, b, count + 1)
  defp common(_a, _b, count), do: count

  defp window(graphemes, prefix, suffix) do
    start = max(prefix - @change_context, 0)
    stop = length(graphemes) - max(suffix - @change_context, 0)

    [
      if(start > 0, do: "…", else: ""),
      graphemes |> Enum.slice(start, stop - start) |> Enum.join(),
      if(stop < length(graphemes), do: "…", else: "")
    ]
    |> Enum.join()
  end

  defp blank(""), do: nil
  defp blank(value), do: value
end
