defmodule BrandoAdmin.Components.Form.Drafts do
  @moduledoc "Recovery capture coordination. It never uses the save/preview accumulators or ships focus."
  use Brando.Tracing.Decorator
  use Gettext, backend: Brando.Gettext

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, push_event: 3, send_update: 2, send_update_after: 3]
  alias Brando.Drafts
  alias Brando.Drafts.Content
  alias Brando.Drafts.Modules
  alias Brando.Drafts.Params
  alias Brando.Drafts.Restore
  alias BrandoAdmin.Components.Form.BlockField.OwnWork
  alias BrandoAdmin.Components.Form.BlockField.Settlement
  alias BrandoAdmin.Components.Form.DraftPreview
  alias BrandoAdmin.Components.Form.DraftRecoveryComponent
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.LockedFields
  alias BrandoAdmin.Components.Form.PendingRows
  alias BrandoAdmin.Components.Form.RelationRows
  alias BrandoAdmin.Components.Form.Rows
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.Components.Form.UnsavedRows

  def init(%{assigns: %{draft: %{initialized?: true}}} = socket), do: socket

  @decorate span("brando.form.drafts_init",
              schema: [:socket, :assigns, :schema],
              entry_id: [:socket, :assigns, :entry, :id]
            )
  def init(socket) do
    if connected?(socket) do
      %{schema: schema, entry: entry, current_user: user, form_blueprint: blueprint} = socket.assigns
      identity = Drafts.identity(schema, entry.id, user.id, blueprint.name)

      blocks =
        Map.new(blueprint.blocks, fn field ->
          {to_string(field.name), Params.snapshot(Map.get(entry, :"entry_#{field.name}") || [])}
        end)

      transformers =
        Map.new(blueprint.transformers, fn {name, _, _} ->
          {to_string(name), Params.snapshot(Map.get(entry, name) || [])}
        end)

      # The baseline is the saved entry. A heavy entry starts recovery once
      # its blocks have loaded, and by then the form may hold edits already
      # (recovered after a reconnect, sent by other editors): those are
      # changes to keep a copy of, not part of the baseline.
      payload = %{
        "main" => main_params(socket, saved_changeset(socket)),
        "blocks" => blocks,
        "transformers" => transformers,
        "modules" => Modules.manifest(blocks)
      }

      baseline = Content.checksum(payload)
      {_, own, _} = SharedText.private_params(socket, main_params(socket, socket.assigns.form.source), [])
      rows = UnsavedRows.work(socket)
      current = Content.checksum(with_rows(%{payload | "main" => put_rows(socket, own, rows)}, rows))

      state = %{
        initialized?: true,
        id: Ecto.UUID.generate(),
        identity: identity,
        environment: Drafts.environment(identity),
        generation: 0,
        persisted: 0,
        baseline: baseline,
        checksum: baseline,
        base_fingerprint: Drafts.fingerprint(entry),
        modules: payload["modules"],
        capture: nil,
        candidates: candidates(socket, identity, baseline),
        open?: false,
        selected: nil,
        error: nil,
        compatible?: false,
        preview: [],
        issues: [],
        unavailable: [],
        save_generation: nil,
        status: :ready,
        saved_at: nil
      }

      socket = put_draft(socket, state)
      # The browser captures what it shows; it is asked to now, rather than at
      # the next keystroke.
      if current != baseline, do: dirty(socket), else: socket
    else
      put_draft(socket, nil)
    end
  rescue
    error ->
      require Logger
      Logger.error("Recovery copies unavailable: #{inspect(error.__struct__)}")
      put_draft(socket, nil)
  end

  # The form an untouched entry opens with (`Form.assign_form/1`), from the
  # entry as it was read (`:opened_entry`): the form's data can have taken in
  # edits by then (an asset delivery bakes the changes). A new entry has no
  # saved state: its baseline is the form with its default values.
  defp saved_changeset(%{assigns: %{entry: %{id: nil}, form: form}}), do: form.source

  defp saved_changeset(%{assigns: %{schema: schema, current_user: user} = assigns}),
    do: schema.changeset(assigns[:opened_entry] || assigns.form.source.data, %{}, user)

  @doc """
  Keeps the entry recovery is baselined against (`:opened_entry`, read by
  `init/1`) while recovery has not started: the entry as read, then as each
  save leaves it. Once recovery has started the baseline lives in its state,
  and nothing more is kept.
  """
  def keep_baseline(%{assigns: %{draft: %{initialized?: true}}} = socket, _entry),
    do: assign(socket, :opened_entry, nil)

  def keep_baseline(socket, entry), do: assign(socket, :opened_entry, entry)

  @doc """
  Sets the form's recovery state, and hands it to the status component.

  The form's own template doesn't read `@draft`: the state changes on every
  autosave, and a change in the form's diff makes LiveView patch the whole
  form (tens of thousands of elements on a case with blocks). The status
  renders in `DraftRecoveryComponent`, which only gets the state on its first
  render (`:draft_seed`) and from here after that.
  """
  def put_draft(socket, draft) do
    socket =
      socket
      |> assign(:draft, draft)
      |> assign(:draft_enabled?, not is_nil(draft))

    shown = shown(socket, draft)

    socket =
      if is_nil(socket.assigns[:draft_seed]) and not is_nil(draft),
        do: assign(socket, :draft_seed, shown),
        else: socket

    for id <- [
          DraftRecoveryComponent.id(socket.assigns.id),
          DraftRecoveryComponent.status_id(socket.assigns.id),
          DraftRecoveryComponent.details_id(socket.assigns.id)
        ] do
      send_update(DraftRecoveryComponent, id: id, state: shown)
    end

    socket
  end

  # A tab that does not edit (another of the editor's tabs does, see
  # `LiveView.Form.Tabs`) offers no copies: the editing tab does, and the
  # copies of a tab still open are that tab's own work. It keeps none of its
  # own either, so its status is the entry's: when it was saved.
  defp shown(socket, %{} = draft) do
    if editing?(socket),
      do: draft,
      else: %{draft | candidates: [], open?: false, status: :ready, checksum: draft.baseline}
  end

  defp shown(_socket, draft), do: draft

  defp editing?(socket), do: socket.assigns[:tab_editing?] != false

  # This tab edits no more: what it shows is the editing tab's work, which
  # that tab keeps copies of. Nothing is captured.
  def dirty(%{assigns: %{tab_editing?: false}} = socket), do: socket

  def dirty(%{assigns: %{draft: %{initialized?: true} = draft}} = socket) do
    socket
    |> put_draft(%{draft | generation: draft.generation + 1, status: :saving})
    |> push_event("b:draft-dirty", %{id: socket.assigns.id})
  end

  def dirty(socket), do: socket

  def capture(%{assigns: %{draft: nil}} = socket, _), do: socket
  def capture(%{assigns: %{processing: true}} = socket, _), do: socket
  def capture(%{assigns: %{blocks_ready?: false}} = socket, _), do: socket

  # The redirect prompt holds back the rows saved elsewhere, so the form's
  # transformers still hold this tab's saved rows as new. The answer marks the
  # draft dirty again.
  def capture(%{assigns: %{pending_permalink_redirect: %{}}} = socket, _), do: socket
  def capture(%{assigns: %{draft: %{capture: capture}}} = socket, _) when not is_nil(capture), do: socket

  # A tab that edits no more captures twice: once as it hands over (the copy
  # goes to the tab that takes over, `release/2`), and once more if it came
  # back from offline with edits it could not apply (`offline/3`).
  def capture(%{assigns: %{tab_editing?: false} = assigns} = socket, params) do
    cond do
      assigns[:tab_release] -> do_capture(socket, params, :release)
      offline?(socket) -> do_capture(socket, offline_params(socket, params), :offline)
      true -> acknowledge(socket, params)
    end
  end

  def capture(socket, params) do
    if offline?(socket),
      do: do_capture(socket, offline_params(socket, params), :offline),
      else: do_capture(socket, params, nil)
  end

  defp block_forms(params) do
    Map.new(params["blocks"] || %{}, fn {uid, encoded} ->
      decoded = Plug.Conn.Query.decode(encoded)
      {uid, decoded["entry_block"] || decoded["child_block"] || %{}}
    end)
  end

  defp do_capture(socket, params, kind) do
    draft = socket.assigns.draft
    id = Ecto.UUID.generate()
    blueprint = socket.assigns.form_blueprint

    expected =
      Enum.map(blueprint.blocks, &{:block, to_string(&1.name)}) ++
        Enum.map(blueprint.transformers, fn {name, _, _} -> {:transformer, to_string(name)} end)

    main = Plug.Conn.Query.decode(params["main"] || "")
    offline = String.split(main["__offline_edits"] || "", " ", trim: true)
    rows = captured_rows(socket, main, offline, kind)
    # Relations another editor's save replaced after the browser drew this
    # form: the copy has them as the form does (`Form.stale_relations/2`).
    stale = RelationRows.stale(socket.assigns[:taken_relations] || %{}, main)

    raw =
      main[socket.assigns.singular]
      |> LockedFields.lock(
        socket.assigns.schema,
        blueprint,
        BrandoAdmin.Authorization.superuser?(socket.assigns.current_user),
        socket.assigns[:locked_values] || {%{}, %{}},
        socket.assigns.entry
      )
      |> PendingRows.drop(socket.assigns.schema, stale ++ EntryRows.fields(socket))

    forms = block_forms(params)

    cs =
      if raw,
        do: socket.assigns.schema.changeset(socket.assigns.entry, raw, socket.assigns.current_user),
        else: socket.assigns.form.source

    cs = Brando.RichText.validate_form(cs, blueprint)
    held = held_relations(main_params(socket, cs), main_params(socket, socket.assigns.form.source), stale)
    {private, comparison, actions} = SharedText.private_params(socket, put_rows(socket, held, rows), offline)

    capture = %{
      id: id,
      generation: draft.generation,
      client_generation: params["generation"],
      request_id: params["request_id"],
      main: private,
      rows: rows,
      actions: actions,
      comparison: comparison,
      parts: %{},
      expected: expected,
      kind: kind
    }

    socket = put_draft(socket, %{draft | capture: capture, status: :saving})

    for field <- blueprint.blocks do
      send_update(BrandoAdmin.Components.Form.BlockField,
        id: "#{socket.assigns.id}-blocks-#{field.name}",
        event: "capture_draft",
        capture_id: id,
        reply_to: socket.assigns.myself,
        forms: forms
      )
    end

    for {name, _, _} <- blueprint.transformers do
      send_update(BrandoAdmin.Components.Form.Transformer,
        id: "#{socket.assigns.form.id}-transformer-#{name}",
        event: "capture_draft",
        capture_id: id,
        reply_to: socket.assigns.myself
      )
    end

    send_update_after(socket.assigns.myself, [event: "draft_timeout", capture_id: id], 10_000)
    finish(socket)
  rescue
    _ -> fail_capture(socket)
  end

  # This editor's own work in the embedded rows. What the browser posts for
  # them is everyone's. A form that came back from offline as a tab that
  # edits no more has its own on the page alone.
  defp captured_rows(socket, main, offline, :offline) do
    singular = socket.assigns.singular
    paths = for name <- offline, [^singular | path] <- [name_path(name)], do: path
    UnsavedRows.work(socket, page: {main[singular], main[Rows.marker_param()], paths})
  end

  defp captured_rows(socket, main, _, _) do
    params = main[socket.assigns.singular]
    params = if is_map(params), do: Map.put(params, Rows.rev_param(), main[Rows.rev_param()])
    UnsavedRows.work(socket, params: params)
  end

  @doc ~S(`entry[quotes][0][text]` as `["entry", "quotes", "0", "text"]`.)
  def name_path(name), do: ~r/[^\[\]]+/ |> Regex.scan(name) |> List.flatten()

  # The lists of a copy as this editor's work alone has them
  defp put_rows(socket, main, rows, entry \\ nil) do
    %{schema: schema, current_user: user} = socket.assigns
    entry = entry || socket.assigns.entry
    UnsavedRows.put_params(socket, main, rows, &main_params(socket, schema.changeset(entry, &1, user)), entry: entry)
  end

  defp with_rows(payload, nil), do: payload
  defp with_rows(payload, rows), do: Map.put(payload, "rows", rows)

  defp held_relations(main, held, stale) do
    Enum.reduce(stale, main, fn field, main ->
      key = to_string(field)
      if Map.has_key?(held, key), do: Map.put(main, key, held[key]), else: Map.delete(main, key)
    end)
  end

  def part(%{assigns: %{draft: %{capture: %{id: id} = capture} = draft}} = socket, id, kind, field, data) do
    capture = %{capture | parts: Map.put(capture.parts, {kind, to_string(field)}, data)}
    socket |> put_draft(%{draft | capture: capture}) |> finish()
  end

  def part(socket, _, _, _, _), do: socket

  def timeout(%{assigns: %{draft: %{capture: %{id: id}}}} = socket, id), do: fail_capture(socket)
  def timeout(socket, _), do: socket

  defp finish(%{assigns: %{draft: %{capture: capture} = draft}} = socket) do
    if Enum.all?(capture.expected, &Map.has_key?(capture.parts, &1)),
      do: save_capture(socket, draft, capture),
      else: socket
  rescue
    _ -> fail_capture(socket)
  end

  defp save_capture(socket, draft, capture) do
    blocks = Map.new(capture.parts, fn {{kind, field}, value} -> {{kind, field}, value} end) |> parts(:block)
    manifest = Modules.manifest(blocks)
    modules = Map.merge(manifest, Map.take(draft.modules, Map.keys(manifest)))

    payload = %{
      "main" => capture.main,
      "blocks" => blocks,
      "transformers" => parts(capture.parts, :transformer),
      "modules" => modules
    }

    payload = payload |> with_actions(capture[:actions]) |> with_rows(capture[:rows]) |> with_working_copy(socket)

    checksum =
      if capture.main != capture.comparison and
           Content.checksum(%{payload | "main" => capture.comparison}) == draft.baseline,
         do: draft.baseline,
         else: Content.restore_checksum(payload, draft.baseline)

    generation = max(capture.generation, draft.persisted + if(checksum != draft.checksum, do: 1, else: 0))

    case persist_capture(socket, draft, checksum, generation, payload) do
      {draft, {:ok, _}} -> mark_capture_saved(socket, draft, capture, modules, checksum, generation)
      _ -> fail_capture(socket)
    end
  end

  # A tab taking over joins the live entry before it restores the copy.
  # Only edits there were when the copy was first opened may be replaced. Keep opaque
  # identities without any other editor's details.
  defp with_working_copy(payload, %{assigns: %{working_copy: revision} = assigns}) when not is_nil(revision) do
    %{fields: fields, blocks: blocks} = assigns.replaced
    replaced = Enum.map(Map.values(fields) ++ Enum.sort(blocks), &Drafts.checksum/1)
    Map.put(payload, "working_copy", %{"revision" => revision, "replaced" => replaced})
  end

  defp with_working_copy(payload, _), do: payload

  defp with_actions(payload, [_ | _] = names), do: Map.put(payload, "actions", names)
  defp with_actions(payload, _), do: payload

  defp persist_capture(socket, draft, checksum, generation, payload) do
    cond do
      checksum == draft.checksum ->
        {draft, {:ok, nil}}

      checksum == draft.baseline ->
        {draft, Drafts.resolve(draft.identity, draft.id, generation)}

      true ->
        write_capture(socket, draft, generation, payload)
    end
  end

  defp mark_capture_saved(socket, draft, capture, modules, checksum, generation) do
    state = %{
      draft
      | capture: nil,
        modules: modules,
        generation: max(draft.generation, generation),
        persisted: generation,
        checksum: checksum,
        status: :saved,
        saved_at: DateTime.utc_now()
    }

    state =
      if checksum == draft.baseline && checksum != draft.checksum,
        do: %{state | id: Ecto.UUID.generate()},
        else: state

    socket
    |> put_draft(state)
    |> push_event("b:draft-saved", %{
      id: socket.assigns.id,
      generation: capture.client_generation,
      request_id: capture.request_id,
      draft_id: state.id
    })
    |> captured(Map.get(capture, :kind))
  end

  # The copy is the other tab's now (the one that took over adopts it), or
  # the editing tab's to offer: this tab writes no more to it.
  #
  # A capture that was under way when the release came has the browser's
  # form from before it: the release's own capture is asked for again, now
  # that the browser has the reply to the first.
  defp captured(socket, kind) do
    socket =
      case {socket.assigns[:tab_release], kind} do
        {%{to: to, fields: fields}, :release} ->
          BrandoAdmin.LiveView.Form.Tabs.hand_over(to, %{draft_id: socket.assigns.draft.id, fields: fields})
          socket |> assign(:tab_release, nil) |> rotate()

        {%{}, _earlier} ->
          push_event(socket, "b:draft-release", %{id: socket.assigns.id})

        {nil, _kind} ->
          socket
      end

    if kind == :offline do
      BrandoAdmin.LiveView.Form.Tabs.offer_copy()
      socket = socket |> assign(:offline_main, nil) |> assign(:offline_blocks, %{}) |> rotate()
      if socket.assigns.tab_editing?, do: refresh_candidates(socket), else: socket
    else
      socket
    end
  end

  defp rotate(%{assigns: %{draft: %{} = draft}} = socket),
    do: put_draft(socket, %{draft | id: Ecto.UUID.generate(), checksum: draft.baseline})

  # Nothing to keep: the browser's work is the editing tab's.
  defp acknowledge(socket, params) do
    push_event(socket, "b:draft-saved", %{
      id: socket.assigns.id,
      generation: params["generation"],
      request_id: params["request_id"],
      draft_id: socket.assigns.draft.id
    })
  end

  ## One tab per user edits (`BrandoAdmin.LiveView.Form.Tabs`)

  @doc """
  Another of the editor's tabs takes over. This tab captures once more,
  what the browser has included, and hands the copy to that tab (`to`),
  naming the `fields` it changed that the field sync doesn't carry (typed
  values that didn't cast);
  without recovery, or when the capture does not come back within
  three seconds, it hands over the copy as it is (`release_timeout/2`).
  """
  def release(socket, to, fields \\ [])

  def release(%{assigns: %{draft: %{initialized?: true}}} = socket, to, fields) do
    token = make_ref()
    send_update_after(socket.assigns.myself, [event: "tab_release_timeout", token: token], release_wait())

    socket
    |> assign(:tab_release, %{to: to, token: token, fields: fields})
    |> push_event("b:draft-release", %{id: socket.assigns.id})
  end

  def release(socket, to, _fields) do
    BrandoAdmin.LiveView.Form.Tabs.hand_over(to, nil)
    socket
  end

  def release_timeout(%{assigns: %{tab_release: %{to: to, token: token} = release, draft: draft}} = socket, token) do
    BrandoAdmin.LiveView.Form.Tabs.hand_over(to, draft && %{draft_id: draft.id, fields: release.fields})
    socket |> assign(:tab_release, nil) |> rotate()
  end

  def release_timeout(socket, _token), do: socket

  defp release_wait, do: 3_000

  @doc """
  This tab took over from another of the editor's tabs. With the other
  tab's copy (`%{draft_id: id}`), it writes on in that copy, which is not
  offered then; returns the copy for the form to take what doesn't sync.
  Without one, the other tab could not hand over, and its copy is offered
  as any is.
  """
  def adopt(%{assigns: %{draft: %{initialized?: true} = draft}} = socket, %{draft_id: id}) when is_binary(id) do
    case Drafts.get(draft.identity, id) do
      %{resolved_at: nil, discarded_at: nil, attempted_at: nil} = copy ->
        draft = %{
          draft
          | id: copy.id,
            generation: max(draft.generation, copy.generation),
            persisted: copy.generation,
            checksum: Content.restore_checksum(copy.payload, draft.baseline),
            modules: Map.merge(copy.payload["modules"] || %{}, draft.modules)
        }

        {socket |> assign(:draft, draft) |> refresh_candidates() |> dirty(), copy}

      _ ->
        {refresh_candidates(socket), nil}
    end
  rescue
    _ -> {socket, nil}
  end

  def adopt(socket, _handover), do: {refresh_candidates(socket), nil}

  @doc "The copies on offer, read again: another tab handed over, or wrote one."
  def refresh_candidates(%{assigns: %{draft: %{initialized?: true} = draft}} = socket) do
    candidates = Enum.reject(candidates(socket, draft.identity, draft.baseline), &(&1.id == draft.id))
    put_draft(socket, %{draft | candidates: candidates})
  rescue
    _ -> socket
  end

  def refresh_candidates(socket), do: socket

  @doc """
  Edits this tab could not apply, because it edits no more: the entry form
  LiveView recovered after a reconnect (`recover_form`, with the fields
  typed into offline), or a block's form (`validate_block` with
  `__offline_edits`). The next capture writes them as a copy, which the
  editing tab offers.
  """
  def offline(socket, :main, params), do: assign(socket, :offline_main, params)

  def offline(socket, {:block, uid}, params),
    do: assign(socket, :offline_blocks, Map.put(socket.assigns[:offline_blocks] || %{}, uid, params))

  defp offline?(socket), do: not is_nil(socket.assigns[:offline_main]) or (socket.assigns[:offline_blocks] || %{}) != %{}

  defp offline_params(socket, params) do
    main =
      case socket.assigns[:offline_main] do
        nil -> params["main"]
        main -> Plug.Conn.Query.encode(main)
      end

    blocks =
      Enum.reduce(socket.assigns[:offline_blocks] || %{}, params["blocks"] || %{}, fn {uid, form}, blocks ->
        Map.put(blocks, uid, Plug.Conn.Query.encode(form))
      end)

    Map.merge(params, %{"main" => main, "blocks" => blocks})
  end

  defp write_capture(socket, draft, generation, payload) do
    version = Brando.Blueprint.Snapshot.get_current_version(socket.assigns.schema)
    opts = [environment: draft[:environment]]

    case Drafts.write(draft.identity, draft.id, generation, payload, draft.base_fingerprint, version, opts) do
      {:error, :closed} ->
        # Another tab can discard/resolve an equivalent copy. Keep that original
        # closed, but store this tab's subsequent edit under a fresh session ID.
        next = %{draft | id: Ecto.UUID.generate()}
        {next, Drafts.write(next.identity, next.id, generation, payload, next.base_fingerprint, version, opts)}

      result ->
        {draft, result}
    end
  end

  defp candidates(socket, identity, baseline, opts \\ []) do
    version = Brando.Blueprint.Snapshot.get_current_version(socket.assigns.schema)
    {:ok, _} = Drafts.resolve_unchanged(identity, baseline, version, opts)
    Drafts.candidates(identity, baseline: baseline, schema_version: version)
  end

  defp parts(parts, kind), do: Map.new(for {{^kind, field}, value} <- parts, do: {field, value})

  defp fail_capture(%{assigns: %{draft: draft}} = socket) when is_map(draft) do
    put_draft(socket, %{draft | capture: nil, status: :error})
  end

  defp fail_capture(socket), do: socket

  def before_save(%{assigns: %{draft: %{save_generation: nil} = draft}} = socket),
    do: put_draft(socket, %{draft | save_generation: draft.generation})

  def before_save(socket), do: socket

  def save_result(%{assigns: %{draft: draft, processing: false}} = socket) when is_map(draft),
    do: put_draft(socket, %{draft | save_generation: nil})

  def save_result(socket), do: socket

  def check_save(%{assigns: %{draft: %{selected: selected} = draft, all_blocks_received?: true}} = socket)
      when not is_nil(selected) do
    blocks =
      Map.new(socket.assigns.block_changesets, fn {field, rows} -> {to_string(field), Params.snapshot(rows || [])} end)

    {_, issues} = Modules.check(blocks, Map.merge(Modules.manifest(blocks), draft.modules))

    if issues == [],
      do: :ok,
      else:
        {:error,
         put_draft(socket, %{
           draft
           | open?: true,
             issues: issues,
             error:
               "A module changed while you were editing. Review the recovery copy or open the saved version before saving.",
             save_generation: nil
         })}
  end

  def check_save(_), do: :ok

  # A scoped read could not verify the write. Keep the previous copy open.
  def saved(%{assigns: %{draft: draft}} = socket, nil, _save) when is_map(draft) do
    socket
    |> put_draft(%{draft | capture: nil, save_generation: nil, status: :error})
    |> push_event("b:draft-reset", %{id: socket.assigns.id, clean: false})
  end

  def saved(%{assigns: %{draft: draft}} = socket, entry, save) when is_map(draft) do
    generation = draft.save_generation || draft.generation
    cs = socket.assigns.schema.changeset(entry, %{}, socket.assigns.current_user)
    main = main_params(socket, cs)
    rows = UnsavedRows.work(socket, entry: entry)
    left = blocks_left(socket, save)
    remaining = remaining(socket, cs, main, UnsavedRows.pending?(rows) or left != %{})
    # Settle copies of the PREVIOUS saved content before switching baselines.
    # Merely hiding them would turn them into apparent unsaved work after save.
    {:ok, _} =
      Drafts.resolve_unchanged(
        draft.identity,
        draft.baseline,
        Brando.Blueprint.Snapshot.get_current_version(socket.assigns.schema),
        compact: true
      )

    unless remaining, do: resolve_saved_copy(draft, generation)

    Drafts.rebind_entry(draft.identity, draft.id, entry.id)
    if draft.selected, do: Drafts.rebind_entry(draft.identity, draft.selected.id, entry.id)
    identity = %{draft.identity | entry_id: entry.id}

    blocks =
      Map.new(socket.assigns.form_blueprint.blocks, fn field ->
        {to_string(field.name), Params.snapshot(Map.get(entry, :"entry_#{field.name}") || [])}
      end)

    transformers =
      Map.new(socket.assigns.form_blueprint.transformers, fn {name, _, _} ->
        {to_string(name), Params.snapshot(Map.get(entry, name) || [])}
      end)

    payload = %{
      "main" => main,
      "blocks" => blocks,
      "transformers" => transformers,
      "modules" => Modules.manifest(blocks)
    }

    checksum = Content.checksum(payload)

    id = if remaining, do: draft.id, else: Ecto.UUID.generate()

    current = %{
      draft
      | id: id,
        identity: identity,
        capture: nil,
        save_generation: nil,
        candidates: Enum.reject(candidates(socket, identity, checksum, compact: true), &(&1.id == id)),
        selected: nil,
        issues: [],
        unavailable: [],
        error: nil,
        open?: false,
        status: :ready,
        base_fingerprint: Drafts.fingerprint(entry),
        modules: payload["modules"],
        baseline: checksum,
        checksum: checksum,
        saved_at: nil
    }

    socket = keep_remaining(socket, current, payload, remaining, {rows, entry, left})

    push_event(socket, "b:draft-reset", %{
      id: socket.assigns.id,
      clean: is_nil(remaining) and draft.generation <= generation
    })
  rescue
    _ -> fail_capture(socket)
  end

  def saved(socket, _, _), do: push_event(socket, "b:draft-reset", %{id: socket.assigns.id, clean: true})

  # The rows and the blocks can have work left when no other field has
  defp remaining(socket, saved, main, more?) do
    case SharedText.remaining(socket, saved, main) do
      nil -> if more?, do: {if(SharedText.copy?(socket), do: %{}, else: main), []}
      remaining -> remaining
    end
  end

  # The block fields with work of this editor's that the save did not store, as
  # the copy holds them. One that can't be copied does not cost the others.
  defp blocks_left(%{assigns: %{current_user: user, block_map: block_map}}, %{blocks_left: blocks_left}) do
    for {field, block_module, _entry_blocks, _opts} <- block_map,
        %{} = blocks <- [blocks_left[field]],
        left = Settlement.attempt("a block field", nil, fn -> field_left(blocks, block_module, user.id) end),
        into: %{},
        do: {to_string(field), left}
  end

  defp blocks_left(_socket, _save), do: %{}

  defp field_left(%{rows: rows} = blocks, block_module, user_id) do
    state = own_blocks(blocks, user_id)
    if state.authors != %{}, do: Settlement.snapshot(state, rows, block_module, user_id)
  end

  # A working copy is this editor's alone
  defp own_blocks(%{state: state}, _user_id), do: state
  defp own_blocks(%{left: left, rows: rows}, user_id), do: Settlement.state(rows, OwnWork.of(left, rows, user_id))

  defp resolve_saved_copy(draft, generation) do
    Drafts.resolve(draft.identity, draft.id, generation, compact: true)
    # Only a complete, successfully saved restore releases the original payload.
    # Failed/partial restores and newer generations retain their recovery content.
    if draft.selected && draft.issues == [] && draft.generation <= generation,
      do: Drafts.resolve_equivalent(draft.identity, draft.selected, compact: true)
  end

  defp keep_remaining(socket, draft, _, nil, _), do: put_draft(socket, draft)

  # A redirect may unmount the browser before it can recapture. Keep
  # this author's pending fields immediately, on the newly saved row.
  defp keep_remaining(socket, draft, payload, {remaining, actions}, {rows, entry, left}) do
    main = put_rows(socket, remaining, rows, entry)
    blocks = Map.merge(payload["blocks"], left)
    payload = %{payload | "main" => main, "blocks" => blocks, "modules" => Modules.manifest(blocks)}
    payload = payload |> with_actions(actions) |> with_rows(rows) |> with_working_copy(socket)
    generation = max(draft.generation, draft.persisted) + 1
    {draft, {:ok, _}} = write_capture(socket, draft, generation, payload)

    saved = %{
      draft
      | generation: generation,
        persisted: generation,
        checksum: Content.restore_checksum(payload, draft.baseline),
        status: :saved,
        saved_at: DateTime.utc_now()
    }

    # The refreshed editor rejoins the live entry. Its next capture
    # cannot speak for the working copy. Offer that copy separately.
    socket = put_draft(socket, saved)
    if SharedText.copy?(socket), do: socket |> rotate() |> refresh_candidates(), else: socket
  end

  @doc """
  Another tab saved the entry, and the form took the saved values in the
  fields it had not edited (`Form.take_saved_entry/1`). Recovery compares
  with the saved entry from now on: the next capture writes this tab's own
  edits against it, or resolves its copy when there are none. Unlike
  `saved/3`, the copy stays open until then: the edits it holds are unsaved.
  """
  def rebase(%{assigns: %{draft: %{initialized?: true} = draft}} = socket, entry) do
    %{schema: schema, form_blueprint: blueprint, current_user: user} = socket.assigns
    saved = schema.changeset(entry, %{}, user)
    payload = saved_payload(blueprint, entry, saved)
    modules = Modules.manifest(payload["blocks"])
    baseline = payload |> Map.put("modules", modules) |> Content.checksum()

    # A capture can already have resolved an intentional undo against
    # the old baseline. Check that the new row still covers this author's
    # edits before leaving their browser idle.
    baseline_only? = draft.checksum == draft.baseline

    clean? =
      draft.generation == draft.persisted and baseline_only? and SharedText.uncovered(socket, saved) == %{} and
        not UnsavedRows.pending?(UnsavedRows.work(socket, entry: entry))

    socket
    |> put_draft(%{
      draft
      | baseline: baseline,
        checksum: if(baseline_only?, do: baseline, else: draft.checksum),
        base_fingerprint: Drafts.fingerprint(entry),
        modules: Map.merge(modules, draft.modules),
        # This tab's own copy holds the edits the form still shows
        candidates: Enum.reject(candidates(socket, draft.identity, baseline), &(&1.id == draft.id))
    })
    |> then(&if(clean?, do: &1, else: dirty(&1)))
  rescue
    _ -> fail_capture(socket)
  end

  def rebase(socket, entry), do: keep_baseline(socket, entry)

  def review(socket, id) do
    case Drafts.get(socket.assigns.draft.identity, id) do
      nil ->
        socket

      selected ->
        entry =
          case fresh_entry(socket) do
            {:ok, entry} -> entry
            _ -> socket.assigns.entry
          end

        # Compare with the freshly loaded saved entry, never the working editor.
        saved_payload =
          saved_payload(socket.assigns.schema, socket.assigns.form_blueprint, entry, socket.assigns.current_user)

        %{schema: schema, form_blueprint: blueprint} = socket.assigns
        loose = UnsavedRows.loose_in(selected.payload["rows"], schema, blueprint)

        put_draft(socket, %{
          socket.assigns.draft
          | selected: selected,
            open?: true,
            error: nil,
            issues: [],
            unavailable: [],
            compatible?: false,
            preview:
              DraftPreview.comparisons(saved_payload, selected.payload, schema: schema, blueprint: blueprint) ++
                DraftPreview.loose(loose)
        })
    end
  end

  def dismiss(socket) do
    draft = socket.assigns.draft
    Enum.each(draft.candidates, &Drafts.dismiss(draft.identity, &1.id))

    put_draft(socket, %{
      draft
      | candidates: candidates(socket, draft.identity, draft.baseline),
        open?: false,
        error: nil
    })
  end

  @doc """
  Keep the recovery panel open and name each skipped selection, including
  those inside rows, galleries and blocks (`Brando.Drafts.Media`).
  """
  def unavailable_assets(socket, []), do: socket

  def unavailable_assets(%{assigns: %{draft: %{} = draft} = assigns} = socket, fields) do
    labels = Brando.Translations.Labels.field_labels(assigns.schema, assigns.form_blueprint)
    unavailable = Enum.map(fields, &asset_location(labels, &1))
    put_draft(socket, %{draft | unavailable: unavailable, open?: true})
  end

  def unavailable_assets(socket, _fields), do: socket

  defp asset_location(labels, {path, field}), do: DraftPreview.media_location(path, field, labels)
  defp asset_location(labels, field), do: {field, asset_label(labels, field)}

  defp asset_label(labels, field), do: Map.get(labels, to_string(field)) || default_label(field)

  # The Meta drawer's image, when the form has no input of its own for it
  defp default_label(:meta_image), do: gettext("Meta image")
  defp default_label(field), do: Phoenix.Naming.humanize(field)

  def discard(socket, id) do
    draft = socket.assigns.draft
    Drafts.discard(draft.identity, id)

    put_draft(socket, %{
      draft
      | candidates: candidates(socket, draft.identity, draft.baseline),
        selected: nil,
        open?: false,
        error: nil,
        issues: [],
        unavailable: []
    })
  end

  def prepare_restore(socket, id, opts) do
    draft = socket.assigns.draft
    socket = EntryRows.read_at(socket)

    with {:ok, original} <- Drafts.begin_restore(draft.identity, id),
         {:ok, entry} <- fresh_entry(socket) do
      # Restoring settles every copy that was on offer, just like "Continue
      # without restoring" does. `begin_restore` only dismisses the chosen copy,
      # so without this the notice returns for the copies passed over — and for
      # equivalent twins of the restored one, since the deduplicated candidate
      # list may not represent the copy that was actually restored. The copies
      # stay listed in the panel; only the notice goes quiet.
      Enum.each(draft.candidates, &Drafts.dismiss(draft.identity, &1.id))

      result = Restore.prepare_copy(original, entry, socket.assigns.schema, socket.assigns.current_user, opts)

      state = %{
        draft
        | selected: original,
          open?: true,
          candidates: candidates(socket, draft.identity, draft.baseline),
          compatible?: false,
          unavailable: []
      }

      case result do
        {:ok, cs, issues, unavailable} ->
          {:ok,
           socket
           |> assign(:entry, entry)
           |> put_draft(%{
             state
             | id: Ecto.UUID.generate(),
               modules: original.payload["modules"] || %{},
               capture: nil,
               base_fingerprint: Drafts.fingerprint(entry),
               error: nil,
               issues: issues
           }), cs, unavailable}

        {:review, reason, issues} ->
          {:error, put_draft(socket, %{state | error: review_message(reason), issues: issues, compatible?: true})}

        {:error, message} ->
          {:error, put_draft(socket, %{state | error: message})}
      end
    else
      _ ->
        {:error,
         put_draft(socket, %{draft | error: "This recovery copy is no longer available.", open?: true, unavailable: []})}
    end
  rescue
    _ ->
      {:error,
       put_draft(socket, %{
         socket.assigns.draft
         | error: "This recovery copy could not be applied. You can continue with the saved entry.",
           open?: true,
           unavailable: []
       })}
  end

  defp review_message(reason) do
    if reason == :entry_changed,
      do: "The saved entry changed after this recovery copy was made. Review it before restoring.",
      else: "Some blocks use modules that have changed. You can recover compatible content and keep the original copy."
  end

  def main_params(socket, changeset), do: main_params(socket.assigns.schema, socket.assigns.form_blueprint, changeset)

  def main_params(schema, blueprint, changeset) do
    allowed = Enum.map(schema.__schema__(:fields), &to_string/1) ++ input_names(blueprint)
    parts = Enum.map(blueprint.blocks, &:"entry_#{&1.name}") ++ Enum.map(blueprint.transformers, &elem(&1, 0))

    changeset
    |> without_part_rows(parts)
    |> Params.snapshot()
    |> Map.take(allowed)
    |> Map.drop(Enum.map([:id, :creator_id, :deleted_at | parts], &to_string/1))
  end

  # Blocks and transformers supply their own snapshots. Skip both the loaded
  # rows and their edits, then still drop any raw input restored for errors.
  defp without_part_rows(%Ecto.Changeset{data: %_{} = data} = cs, parts) do
    fields = Enum.filter(parts, &match?({_, %{cardinality: :many}}, cs.types[&1]))
    # Keep the iteration order of changes: a picked asset and its FK can write the same key.
    changes = Enum.reduce(fields, cs.changes, &Map.replace(&2, &1, []))
    %{cs | data: Ecto.reset_fields(data, fields), changes: changes}
  end

  defp without_part_rows(changeset, _parts), do: changeset

  @doc """
  A saved entry in the shape of a recovery payload (`"main"`, `"blocks"`,
  `"transformers"`), so `DraftPreview.comparisons/3` can compare it with a
  recovery copy or with another saved state of the entry, such as a revision.
  """
  def saved_payload(schema, blueprint, entry, user),
    do: saved_payload(blueprint, entry, schema.changeset(entry, %{}, user))

  defp saved_payload(blueprint, %schema{} = entry, saved) do
    %{
      "main" => main_params(schema, blueprint, saved),
      "blocks" =>
        Map.new(blueprint.blocks, fn field ->
          {to_string(field.name), Params.snapshot(Map.get(entry, :"entry_#{field.name}") || [])}
        end),
      "transformers" =>
        Map.new(blueprint.transformers, fn {name, _, _} ->
          {to_string(name), Params.snapshot(Map.get(entry, name) || [])}
        end)
    }
  end

  defp fresh_entry(%{assigns: %{entry: %{id: nil} = entry}}), do: {:ok, entry}

  defp fresh_entry(socket) do
    %{schema: schema, entry: entry, form_blueprint: blueprint} = socket.assigns
    query = Brando.Blueprint.Forms.resolve_query(blueprint.query, entry.id)

    query =
      if is_nil(blueprint.query), do: Map.put(query, :preload, Brando.Blueprint.Preloads.for_schema(schema)), else: query

    apply(schema.__modules__().context, :"get_#{schema.__naming__().singular}", [Map.put(query, :with_deleted, true)])
  end

  @doc "The names of the inputs `blueprint` declares, in its tabs."
  def input_names(blueprint), do: Enum.flat_map(blueprint.tabs, &field_names/1)

  defp field_names(%{fields: fields}), do: Enum.flat_map(fields, &field_names/1)
  defp field_names(%{name: name}) when not is_nil(name), do: [to_string(name)]
  defp field_names(_), do: []
end
