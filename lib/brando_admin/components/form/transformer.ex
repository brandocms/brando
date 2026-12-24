defmodule BrandoAdmin.Components.Form.Transformer do
  @moduledoc """
  Stream-based transformer component for managing has_many associations
  with bulk media uploads (images and/or videos).

  Unlike the changeset-based Subform approach, this component:
  - Owns its items as a LiveView stream (no `inputs_for`)
  - Does not touch the parent form changeset during editing
  - Collects data at save time via the signal-and-collect pattern

  Supports three transformer styles:
  - `{:transformer, :image_field}` — image-only (backward compatible)
  - `{:transformer, [:image_field]}` — image-only (list syntax)
  - `{:transformer, [:image_field, :video_field]}` — mixed media
  """
  use BrandoAdmin, :live_component

  alias BrandoAdmin.Components.Assets.ProviderVideoUpload
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.Subform
  alias BrandoAdmin.Components.Form.Visibility

  import Ecto.Changeset, only: [change: 2]

  use Gettext, backend: Brando.Gettext

  @image_extensions ~w(.jpg .jpeg .png .gif .webp .svg)
  @video_extensions ~w(.mp4 .webm .mov .avi .ogv)

  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized?, false)
     |> assign(:items, [])
     |> assign(:open_entries, MapSet.new())
     |> assign(:picking_dom_id, nil)
     |> assign(:editing_dom_id, nil)
     |> assign(:sent_dom_ids, [])
     |> assign(:base_ids, [])
     |> assign(:dropped_refs, MapSet.new())
     |> assign(:upload_errors, [])}
  end

  # --- Update handlers ---

  def update(%{event: "capture_draft", capture_id: id, reply_to: target}, socket) do
    data =
      socket.assigns.items
      |> Enum.reject(& &1.pending)
      |> Enum.with_index()
      |> Enum.map(fn {item, idx} ->
        item.source
        |> Brando.Drafts.Params.snapshot()
        |> Map.merge(Brando.Drafts.Params.snapshot(item.changes))
        |> Map.put("sequence", idx)
      end)

    send_update(target,
      event: "draft_part",
      capture_id: id,
      kind: :transformer,
      field: socket.assigns.relation_key,
      data: data
    )

    {:ok, socket}
  end

  def update(%{event: "restore_draft", field: field}, socket) do
    socket |> drop_uploads(socket.assigns.items) |> assign(:field, field) |> initialize()
  end

  def update(%{event: "fetch_transformer_data", tag: tag}, socket) do
    items = socket.assigns.items
    relation_key = socket.assigns.relation_key
    form_id = socket.assigns.form_id

    # Placeholders have no asset yet, so they cannot be persisted. Saving mid
    # batch keeps everything already delivered and leaves the rest uploading —
    # dropping them silently would look like data loss, so say so.
    {pending, ready} = Enum.split_with(items, & &1.pending)

    # Build save-time data: changesets for existing records, maps for new
    save_data =
      ready
      |> Enum.with_index()
      |> Enum.map(fn {item, idx} ->
        fields_with_sequence = Map.put(item.changes, :sequence, idx)

        if item.is_new do
          Map.merge(item.source, fields_with_sequence)
        else
          change(item.source, fields_with_sequence)
        end
      end)

    send_update(BrandoAdmin.Components.Form,
      id: form_id,
      event: "provide_transformer_data",
      transformer_field: relation_key,
      transformer_data: save_data,
      tag: tag
    )

    # A comparison may collect a different set of rows while a save
    # waits for the browser. Keep the IDs of the rows the save received.
    socket = if match?({:impact, _}, tag), do: socket, else: assign(socket, :sent_dom_ids, Enum.map(ready, & &1.dom_id))
    {:ok, maybe_warn_about_pending(socket, pending)}
  end

  # A save that stays on the form wrote the rows this transformer sent last,
  # in the order sent: `written`, as the save returned them. Each item sent
  # becomes its written row: one added here is no longer new, so the next
  # save updates it, or leaves it alone when nothing changed, rather than
  # deleting it and inserting a copy. Changes made since the rows were sent
  # stay. Rows that don't line up with what was sent are left as they are.
  #
  # `rows` are the rows the entry holds after the save, read back. Another
  # editor's save that landed after this transformer sent its rows (the
  # Form takes no other save while its own runs) can have changed values
  # this save left alone: an item stores the row read back with its id. It
  # can also have added rows or removed some: the items take them, on the
  # written rows as their base, as after any other editor's save
  # (`entry_saved_elsewhere`).
  def update(%{event: "entry_saved", rows: rows} = assigns, socket) do
    written = Enum.sort_by(assigns[:written] || rows, &Map.get(&1, :sequence))
    {written_items, taken?} = written_items(socket.assigns, written)
    read = Map.new(rows, &{&1.id, &1})
    items = Enum.map(written_items, &read_back(&1, read, socket.assigns.asset_fields))
    fields = socket.assigns.relation_module.__schema__(:fields)

    # A listing draws the row it gets (its id, say): a row that was new and is
    # now saved is drawn again, under the DOM id it has, and so is a row
    # another editor's save changed after this save wrote it. Rows that were
    # saved before keep their cards, and with them what the browser put on a
    # card (a drop highlight, a drag in progress).
    socket =
      for {item, {as_written, _written}, before} <- Enum.zip([items, written_items, socket.assigns.items]),
          (before.is_new and not item.is_new) or drawn(item, fields) != drawn(as_written, fields),
          reduce: socket do
        acc -> stream_insert(acc, :transformer_items, stream_entry(item))
      end

    socket =
      socket
      |> assign(:items, items)
      |> assign(:sent_dom_ids, [])
      |> put_base_ids(taken?, written)

    {:ok, if(taken? and row_ids(rows) != row_ids(written), do: take_saved_rows(socket, rows), else: socket)}
  end

  # Another editor saved the entry, and the Form took the save
  # (`take_saved_entry`): these are the rows the entry holds now. The items
  # become those rows, with this editor's unsaved changes kept (`base_ids`
  # are the rows the items were built on, to tell them): a row it added, a
  # value it changed and has not saved (over the saved value, as an entry
  # field this editor changed keeps its value), a row it removed, and its
  # order when it reordered the rows. A row only the save has goes after the
  # row it follows there. A row the save removed goes, with any change made
  # to it here. With no unsaved change here, the items are the saved rows
  # as they are, and the next save leaves them alone.
  def update(%{event: "entry_saved_elsewhere"}, %{assigns: %{initialized?: false}} = socket), do: {:ok, socket}

  def update(%{event: "entry_saved_elsewhere", rows: rows}, socket), do: {:ok, take_saved_rows(socket, rows)}

  def update(%{event: "image_updated", image: image}, socket) do
    update_item_asset(socket, socket.assigns.image_field, image)
  end

  # Delivered by the form's pending-image registry once processing finishes —
  # this is what swaps the "Processing" card for the real thumbnail.
  def update(%{event: "image_processed", image: image}, socket) do
    update_item_asset(socket, socket.assigns.image_field, image)
  end

  def update(%{event: "video_updated", video: video}, socket) do
    update_item_asset(socket, socket.assigns.video_field, video)
  end

  # A video uploaded in the picker goes to the row it was uploaded for
  # (`pick_context`), if the row still shows what it showed then; the editor
  # may have opened the picker for another row meanwhile.
  def update(%{event: "select_video", id: id, pick_context: dom_id} = assigns, socket) when is_binary(dom_id) do
    field = socket.assigns.video_field
    shown = current_asset_id(socket, dom_id, field)

    with true <- Brando.Uploads.AssetIntent.current_selection?(assigns[:expected_asset_id], shown),
         index when is_integer(index) <- Enum.find_index(socket.assigns.items, &(&1.dom_id == dom_id)),
         {:ok, video} <- Brando.Videos.get_video(id) do
      socket = put_item_asset(socket, index, field, video)
      {:ok, if(socket.assigns.picking_dom_id == dom_id, do: assign(socket, :picking_dom_id, nil), else: socket)}
    else
      _ -> {:ok, socket}
    end
  end

  # VideoPicker reports a grid selection as a send_update rather than an event.
  def update(%{event: "select_video", id: id}, socket) do
    case Brando.Videos.get_video(id) do
      {:ok, video} -> {:ok, select_asset(socket, socket.assigns.video_field, video)}
      _error -> {:ok, socket}
    end
  end

  # A video added in the picker from a URL or a provider's library.
  def update(%{event: "video_created_from_url", video_data: %{id: id}}, socket) do
    update(%{event: "select_video", id: id}, socket)
  end

  # Delivered by the sticky UploadManager. The ref is the one the client
  # registered its placeholder under; without it — an upload started somewhere
  # the batch never registered — we simply append.
  #
  # Images ride the manager too, rather than a component-local allow_upload:
  # LiveView routes upload *progress* by the file input's form owner, and this
  # component's input necessarily sits inside the entry form, which belongs to
  # the Form component. A component-local upload preflights correctly and then
  # crashes on the first progress tick with an unknown upload ref.
  def update(%{event: "upload_complete", asset: %Brando.Videos.Video{} = video} = assigns, socket) do
    deliver(socket, Map.get(assigns, :ref), socket.assigns.video_field, video, &append_video_item/2)
  end

  def update(%{event: "upload_complete", asset: %Brando.Images.Image{} = image} = assigns, socket) do
    deliver(socket, Map.get(assigns, :ref), socket.assigns.image_field, image, &append_image_item/2)
  end

  def update(assigns, socket) do
    read_generation = socket.assigns[:read_generation]
    socket = assign(socket, assigns)

    if socket.assigns.initialized? do
      {:ok, redraw_for_reads(socket, read_generation)}
    else
      initialize(socket)
    end
  end

  # The form's `read_generation` changed: what the editor may read can have
  # changed. Entries render in a stream, and only an entry inserted again
  # renders again, so an `:entries` input in them checks its rows again only
  # once they are.
  defp redraw_for_reads(%{assigns: %{read_generation: generation}} = socket, previous) when generation != previous do
    if Enum.any?(socket.assigns.subform.sub_fields, &(&1.type == :entries)),
      do: stream(socket, :transformer_items, Enum.map(socket.assigns.items, &stream_entry/1)),
      else: socket
  end

  defp redraw_for_reads(socket, _previous), do: socket

  # A file for a card that stopped waiting for it (`drop_uploads/2`) is left
  # out.
  defp deliver(socket, ref, asset_field, asset, append_fun) do
    dropped? = MapSet.member?(socket.assigns.dropped_refs, ref)

    case find_upload(socket.assigns.items, ref) do
      nil when dropped? -> {:ok, update(socket, :dropped_refs, &MapSet.delete(&1, ref))}
      nil -> {:ok, append_fun.(socket, asset)}
      {index, :pending} -> {:ok, resolve_pending_item(socket, index, asset_field, asset)}
      {index, :replacing} -> {:ok, resolve_replacement(socket, index, asset_field, asset)}
    end
  end

  defp update_item_asset(socket, nil, _asset), do: {:ok, socket}

  defp update_item_asset(socket, asset_key, asset) do
    items = socket.assigns.items
    asset_id_key = :"#{asset_key}_id"

    case Enum.find_index(
           items,
           &(Map.get(&1.source, asset_id_key) == asset.id ||
               Map.get(&1.changes, asset_id_key) == asset.id)
         ) do
      nil ->
        {:ok, socket}

      idx ->
        item = Enum.at(items, idx)

        updated_source =
          if item.is_new, do: item.source, else: Map.put(item.source, asset_key, asset)

        updated_item = %{
          item
          | source: updated_source,
            assets: Map.put(item.assets, asset_key, asset)
        }

        updated_items = List.replace_at(items, idx, updated_item)

        {:ok,
         socket
         |> assign(:items, updated_items)
         |> stream_insert(:transformer_items, stream_entry(updated_item))}
    end
  end

  # --- Initialization ---

  defp initialize(socket) do
    streamed? = socket.assigns.initialized?
    field = socket.assigns.field
    subform = socket.assigns.subform

    # Normalize style: {:transformer, :field} → [:field], {:transformer, [:f1, :f2]} → [:f1, :f2]
    asset_fields = normalize_asset_fields(subform.style)

    parent_schema = field.form.data.__struct__
    relation = Brando.Blueprint.Relations.__relation__(parent_schema, subform.name)
    relation_module = get_in(relation, [Access.key(:opts), Access.key(:module)])

    # Determine which asset fields are images and which are videos
    {image_field, image_cfg} = resolve_asset_field(relation_module, asset_fields, :image)
    {video_field, video_cfg} = resolve_asset_field(relation_module, asset_fields, :video)

    # Get existing items from the changeset. A recovery copy restored or
    # handed over by another tab (`restore_draft`) holds each row the editor
    # removed as a changeset `cast_assoc` marked for removal, put first: it
    # is no row here, so the next save deletes it, and the other rows keep
    # the copy's order.
    existing =
      field.form.source
      |> Ecto.Changeset.get_assoc(subform.name)
      |> List.wrap()
      |> Enum.reject(&(&1.action in [:replace, :delete]))

    items = Enum.map(existing, &recovery_item(&1, asset_fields))

    stream_entries = Enum.map(items, &stream_entry/1)

    image_max_size = (image_cfg && Brando.Utils.try_path(image_cfg, [:size_limit])) || 4_000_000

    # Determine video upload strategy
    upload_strategy =
      if video_cfg do
        Map.get(video_cfg, :upload_strategy) || Brando.default_video_upload_strategy()
      else
        nil
      end

    video_upload_available? =
      video_cfg &&
        Brando.Uploads.video_upload_available?(%{video_cfg | upload_strategy: upload_strategy})

    {:ok,
     socket
     |> assign(:initialized?, true)
     |> assign(:items, items)
     |> assign(:base_ids, base_ids(Map.get(field.form.data, subform.name), items))
     |> assign(:relation_key, subform.name)
     |> assign(:image_field, image_field)
     |> assign(:video_field, video_field)
     |> assign(:image_cfg, image_cfg)
     |> assign(:video_cfg, video_cfg)
     |> assign(:asset_fields, asset_fields)
     |> assign(:relation_module, relation_module)
     |> assign(:relation_type, relation.type)
     |> assign(:sequenced?, sequenced?(relation, relation_module))
     |> assign(:upload_strategy, upload_strategy)
     |> assign(:video_upload_available?, video_upload_available?)
     |> assign(:add_entry?, Map.get(subform, :add_entry, true))
     |> assign(:layout, if(subform.listing, do: Map.get(subform, :layout, :list), else: :list))
     |> assign(:image_max_size, image_max_size)
     |> assign(:video_max_size, video_max_size(video_cfg))
     |> configure_stream(streamed?)
     |> stream(:transformer_items, stream_entries, reset: true)}
  end

  # Without this the stream prefixes its DOM ids ("transformer_items-<id>"),
  # and every handler that looks an entry up by the dom_id the markup sent
  # back — toggle, remove, field edits, reorder — silently matches nothing.
  # Once only: a restored copy (`restore_draft`) initializes the items again,
  # and LiveView refuses to configure a stream already streamed.
  defp configure_stream(socket, true = _streamed?), do: socket
  defp configure_stream(socket, false), do: stream_configure(socket, :transformer_items, dom_id: & &1.id)

  # Mirrors Brando.Uploads' resolution so the browser can reject an oversized
  # file before it registers a placeholder for it.
  defp video_max_size(nil), do: nil

  defp video_max_size(cfg) do
    case Map.get(cfg, :size_limit) do
      limit when is_integer(limit) and limit > 0 -> limit
      _ -> Brando.Uploads.max_file_size()
    end
  end

  defp normalize_asset_fields({:transformer, fields}) when is_list(fields), do: fields
  defp normalize_asset_fields({:transformer, field}) when is_atom(field), do: [field]

  defp resolve_asset_field(relation_module, asset_fields, expected_type) do
    Enum.find_value(asset_fields, {nil, nil}, fn field_name ->
      asset = Brando.Blueprint.Assets.__asset__(relation_module, field_name)

      if asset && asset.type == expected_type do
        %{cfg: cfg} = Brando.Blueprint.Assets.__asset_opts__(relation_module, field_name)
        {field_name, cfg}
      end
    end)
  end

  defp sequenced?(relation, relation_module) do
    case relation.type do
      :has_many -> relation_module.has_trait(Brando.Trait.Sequenced)
      :embeds_many -> true
      _ -> false
    end
  end

  defp stream_entry(item) do
    %{id: item.dom_id, item: item}
  end

  # --- Render ---

  def render(assigns) do
    assigns =
      assigns
      |> assign(:editing_item, Enum.find(assigns.items, &(&1.dom_id == assigns.editing_dom_id)))
      |> assign(:listing_context, listing_context(assigns))

    ~H"""
    <fieldset>
      <Primitives.field_base
        field={@field}
        label={@label}
        instructions={@instructions}
        class="subform"
        meta_top
      >
        <div
          id={"#{@id}-uploader"}
          class="transformer-uploader"
          phx-hook="Brando.TransformerUploader"
          data-target={@myself}
          data-image-accept={@image_field && image_accept()}
          data-image-max-size={@image_field && @image_max_size}
          data-video-accept={@video_field && @video_upload_available? && video_accept()}
          data-video-max-size={@video_max_size}
          data-video-mode={video_mode(@video_field, @video_upload_available?, @upload_strategy)}
          data-video-hook-id={"#{@id}-video-uploader"}
          data-component-id={@id}
          data-config-target={
            @video_field &&
              Brando.Assets.ConfigTarget.serialize({:video, @relation_module, @video_field})
          }
          data-image-config-target={
            @image_field &&
              Brando.Assets.ConfigTarget.serialize({:image, @relation_module, @image_field})
          }
        >
          <.empty_state :if={@items == []} />
          <%!-- The sortable hook must sit on the stream container itself:
                Sortable only drags direct children, and the phx-update="stream"
                div would otherwise stand between it and the entries. --%>
          <div>
            <div
              id={"#{@id}-stream"}
              class={["transformer-entries", "layout-#{@layout}"]}
              phx-update="stream"
              phx-hook="Brando.TransformerSortable"
              data-sortable={to_string(@sequenced?)}
            >
              <div
                :for={{dom_id, entry} <- @streams.transformer_items}
                id={dom_id}
                class={[
                  "transformer-entry",
                  "subform-entry",
                  "group",
                  entry.item.pending && "pending",
                  entry.item.pending && entry.item.pending.status == :error && "failed",
                  entry.item.replacing && "replacing",
                  (@subform.listing || entry.item.pending) && dom_id not in @open_entries && "listing"
                ]}
                data-id={dom_id}
                data-replace-dom-id={is_nil(entry.item.pending) && dom_id}
                data-replace-label={gettext("Drop to replace")}
              >
                <div class="subform-tools">
                  <Subform.subentry_edit
                    :if={@subform.listing && is_nil(entry.item.pending)}
                    on_click={JS.push("toggle_entry", value: %{dom_id: dom_id}, target: @myself)}
                    open={dom_id in @open_entries}
                  />
                  <button
                    type="button"
                    class="subform-delete"
                    aria-label={gettext("Remove entry")}
                    phx-click={JS.push("remove_entry", value: %{dom_id: dom_id}, target: @myself)}
                  >
                    <.icon name="x" />
                  </button>
                </div>
                <.item_listing
                  item={entry.item}
                  image_field={@image_field}
                  video_field={@video_field}
                  relation_module={@relation_module}
                  subform={@subform}
                  context={@listing_context}
                  myself={@myself}
                />
                <div
                  :if={
                    is_nil(entry.item.pending) && @layout == :list && (is_nil(@subform.listing) || dom_id in @open_entries)
                  }
                  class="subform-fields"
                >
                  <.item_fields
                    item={entry.item}
                    subform={@subform}
                    image_field={@image_field}
                    video_field={@video_field}
                    relation_module={@relation_module}
                    myself={@myself}
                    current_user={@current_user}
                  />
                </div>
              </div>
            </div>
          </div>
          <%!-- A permanent target, not a hover-only hint: drag and drop is
                invisible as an affordance unless something says so before the
                drag starts. Clicking it opens the combined picker. --%>
          <div class="transformer-dropzone" data-pick="files">
            <.icon name="upload" />
            <span>{dropzone_label(@image_field, @video_field, @video_upload_available?)}</span>
          </div>
          <div class="actions">
            <Subform.subentry_add
              :if={@add_entry?}
              on_click={JS.push("add_entry", target: @myself)}
            />
            <.upload_button
              :if={@image_field && @video_field && @video_upload_available?}
              kind="files"
              label={gettext("Upload files")}
            />
            <.upload_button :if={@image_field} kind="images" label={gettext("Pick images")} />
            <.upload_button
              :if={@video_field && @video_upload_available?}
              kind="videos"
              label={gettext("Pick videos")}
            />
            <Subform.sort_by_filename on_click={JS.push("sort_by_filename", target: @myself)} />
          </div>
          <div
            :if={@video_field && @video_upload_available? && provider_strategy?(@upload_strategy)}
            id={"#{@id}-video-uploader"}
            phx-hook={video_uploader_hook(@upload_strategy)}
            data-target={@myself}
          />
          <.rejected_files :if={@upload_errors != []} errors={@upload_errors} myself={@myself} />

          <%!-- Grid entries are cards a couple of hundred pixels wide; an
                expanded form cannot fit inside one. Edit in a modal instead and
                leave the card showing only what it can show well. --%>
          <Content.modal
            :if={@layout == :grid}
            id={"#{@id}-entry-modal"}
            title={entry_modal_title(@relation_module, @editing_item)}
            medium
            show={@editing_dom_id != nil}
            close={JS.push("close_entry", target: @myself)}
          >
            <.item_fields
              :if={@editing_item}
              item={@editing_item}
              subform={@subform}
              image_field={@image_field}
              video_field={@video_field}
              relation_module={@relation_module}
              myself={@myself}
              current_user={@current_user}
            />
          </Content.modal>
        </div>
      </Primitives.field_base>
    </fieldset>
    """
  end

  defp rejected_files(assigns) do
    ~H"""
    <div class="transformer-upload-errors">
      <div :for={error <- @errors} class="transformer-upload-error">
        <.icon name="triangle-alert" />
        <span class="filename">{error.filename}</span>
        <span class="reason">{error.reason}</span>
      </div>
      <button type="button" class="btn btn--sm" phx-click={JS.push("dismiss_upload_errors", target: @myself)}>
        {gettext("Dismiss")}
      </button>
    </div>
    """
  end

  defp empty_state(assigns) do
    ~H"""
    <div class="subform-empty">&rarr; {gettext("No associated entries")}</div>
    """
  end

  # Inert markup — Brando.TransformerUploader owns the click, so a picked file
  # and a dropped file take exactly the same path. `kind` only decides which
  # extensions the OS dialog offers; everything is validated again on intake.
  defp upload_button(assigns) do
    ~H"""
    <button type="button" class="upload-button" data-pick={@kind}>
      <.icon name={upload_button_icon(@kind)} />
      {@label}
    </button>
    """
  end

  defp upload_button_icon("images"), do: "image"
  defp upload_button_icon("videos"), do: "video"
  defp upload_button_icon(_kind), do: "upload"

  defp dropzone_label(_image_field, video_field, video_available?)
       when not is_nil(video_field) and video_available? do
    gettext("Drop images and videos here, or click to pick")
  end

  defp dropzone_label(image_field, _video_field, _video_available?) when not is_nil(image_field) do
    gettext("Drop images here, or click to pick")
  end

  defp dropzone_label(_image_field, _video_field, _video_available?) do
    gettext("Drop videos here, or click to pick")
  end

  defp item_listing(assigns) do
    item = assigns.item
    data = resolve_item_data(item)
    image = assigns.image_field && resolve_asset(item, data, assigns.image_field)
    video = assigns.video_field && resolve_asset(item, data, assigns.video_field)

    entry =
      listing_entry(data, assigns.relation_module, [
        {assigns.image_field, image},
        {assigns.video_field, video}
      ])

    assigns =
      assigns
      |> assign(:image, image)
      |> assign(:video, video)
      |> assign(:entry, entry)
      |> assign(:pending, item.pending)
      |> assign(:replacing, Map.get(item, :replacing))
      |> assign(:listing_assigns, listing_assigns(entry, item.dom_id, assigns.myself, assigns.context))

    ~H"""
    <div :if={@pending} class="subform-listing pending-listing">
      <div class="img-sq">
        <div class="img-placeholder">
          <.icon name={if @pending.kind == :video, do: "video", else: "image"} />
        </div>
      </div>
      <div class="subform-listing-row">
        <div class="pending-filename">{@pending.filename}</div>
        <div :if={@pending.status == :error} class="pending-error">{@pending.error}</div>
        <div :if={@pending.status != :error} class="pending-progress">
          <div class="progress-bar">
            <div class="progress-fill" style={"width: #{@pending.progress}%"} />
          </div>
          <small>{pending_status_label(@pending)}</small>
        </div>
      </div>
    </div>
    <div :if={is_nil(@pending)} class="subform-listing">
      <%= cond do %>
        <% @image -> %>
          <div class="img-sq">
            <%= if @image.status != :unprocessed do %>
              <img src={Brando.Utils.img_url(@image, :thumb, prefix: Brando.Utils.media_url())} />
            <% else %>
              <div class="img-placeholder"><.icon name="refresh-cw" /></div>
            <% end %>
          </div>
        <% @video -> %>
          <div class="img-sq">
            <%= if thumbnail = @video.status == :ready && video_thumbnail_url(@video) do %>
              <img src={thumbnail} />
            <% else %>
              <div class="img-placeholder"><.icon name="refresh-cw" /></div>
            <% end %>
          </div>
        <% true -> %>
          <div class="img-sq">
            <div class="img-placeholder"><.icon name="image" /></div>
          </div>
      <% end %>
      <%!-- A file dropped on the card is on its way in. The card keeps its
            current asset (and saves with it) until the new one lands. --%>
      <div :if={@replacing} class="replace-overlay">
        <div class="replace-filename">{@replacing.filename}</div>
        <div class="pending-progress">
          <div class="progress-bar">
            <div class="progress-fill" style={"width: #{@replacing.progress}%"} />
          </div>
          <small>{replacing_status_label(@replacing)}</small>
        </div>
        <button
          type="button"
          class="btn btn--sm replace-cancel"
          phx-click={JS.push("cancel_replacement", value: %{dom_id: @item.dom_id}, target: @myself)}
        >
          {gettext("Cancel")}
        </button>
      </div>
      <div class="subform-listing-row">
        <%= if @subform.listing do %>
          {Phoenix.LiveView.TagEngine.component(
            @subform.listing,
            @listing_assigns,
            {__ENV__.module, __ENV__.function, __ENV__.file, __ENV__.line}
          )}
        <% end %>
      </div>
    </div>
    """
  end

  # What a transformer's `listing:` component receives. Every listing gets its
  # entry, its DOM id and this component as `target`, which is what
  # `set_field/4` needs. With `listing_context`, it also gets its `index` and
  # every `entries` in order, so it can render what depends on its neighbours
  # (a position, which entries share a row) — see `listing_context/1`.
  defp listing_assigns(entry, dom_id, target, nil), do: %{entry: entry, dom_id: dom_id, target: target}

  defp listing_assigns(entry, dom_id, target, %{entries: entries, index: index}) do
    %{entry: entry, dom_id: dom_id, target: target, index: Map.get(index, dom_id), entries: entries}
  end

  # The saved-to-be entries in order (placeholders have no asset yet and are
  # left out, as at save), and each one's position among them. Only built when
  # the subform asks for it: every entry then re-renders on every change.
  defp listing_context(%{subform: %{listing: listing, listing_context: true}, items: items} = assigns)
       when not is_nil(listing) do
    ready = Enum.reject(items, & &1.pending)

    %{
      entries: Enum.map(ready, &item_entry(&1, assigns)),
      index: ready |> Enum.with_index() |> Map.new(fn {item, index} -> {item.dom_id, index} end)
    }
  end

  defp listing_context(_assigns), do: nil

  defp item_entry(item, %{relation_module: relation_module, image_field: image_field, video_field: video_field}) do
    data = resolve_item_data(item)

    listing_entry(data, relation_module, [
      {image_field, image_field && resolve_asset(item, data, image_field)},
      {video_field, video_field && resolve_asset(item, data, video_field)}
    ])
  end

  @doc """
  A click that sets one field on one transformer entry, for buttons in a
  `listing:` component — a size switch on a card, say. `target` and `dom_id`
  are the listing's `@target` and `@dom_id`; `field` must be one of the
  subform's inputs, and the value is cast like the entry's own fields are.

      <button phx-click={Transformer.set_field(@target, @dom_id, :size, :large)}>
        Large
      </button>
  """
  def set_field(target, dom_id, field, value) do
    JS.push("update_field",
      value: %{dom_id: dom_id, field: to_string(field), value: to_string(value)},
      target: target
    )
  end

  defp item_fields(assigns) do
    item = assigns.item
    data = resolve_item_data(item)

    # A row not saved yet holds a plain map, which `change/2` refuses; its
    # fields are drawn from a struct of the related schema, as its listing is.
    changeset = data |> item_struct(assigns.relation_module) |> change(item.changes)
    form = Phoenix.HTML.FormData.to_form(changeset, as: "transformer_item", id: item.dom_id)

    # Asset fields get their own picker row rather than a regular input — the
    # standard image/video inputs bind to a changeset field path, and a
    # transformer item deliberately has none.
    skip_fields = [assigns.image_field, assigns.video_field] |> Enum.reject(&is_nil/1)

    assigns =
      assigns
      |> assign(:item_form, form)
      |> assign(:skip_fields, skip_fields)
      |> assign(:image_asset, assigns.image_field && resolve_asset(item, data, assigns.image_field))
      |> assign(:video_asset, assigns.video_field && resolve_asset(item, data, assigns.video_field))

    ~H"""
    <div class="transformer-assets">
      <.asset_picker
        :if={@image_field}
        kind="image"
        label={gettext("Image")}
        asset={@image_asset}
        item={@item}
        myself={@myself}
      />
      <.asset_picker
        :if={@video_field}
        kind="video"
        label={gettext("Video")}
        asset={@video_asset}
        item={@item}
        myself={@myself}
      />
    </div>
    <%!-- These inputs sit inside the main form, so their changes would go to
          its `validate` and be lost. The hook sends them here instead, as
          `update_field`. --%>
    <div
      id={"#{@item.dom_id}-fields"}
      phx-hook="Brando.TransformerFields"
      data-dom-id={@item.dom_id}
      data-target={@myself}
    >
      <div
        :for={input <- @subform.sub_fields}
        :if={
          input.name not in @skip_fields and input.type not in [:image, :video] and
            not Visibility.hidden?(input.opts, @item_form)
        }
        class="field-wrapper"
      >
        <Primitives.input
          id={"#{@item.dom_id}-input-#{input.name}"}
          field={@item_form[input.name]}
          label={nil}
          instructions={nil}
          placeholder={nil}
          opts={input.opts}
          type={input.type}
          current_user={@current_user}
          target={@myself}
        />
      </div>
    </div>
    """
  end

  # "Edit artwork: The Reins" — the relation's singular, and the entry's title
  # once it has one.
  defp entry_modal_title(module, item) do
    singular =
      if module && function_exported?(module, :__translations__, 0),
        do: module |> Brando.Blueprint.get_singular() |> String.downcase(),
        else: gettext("entry")

    heading = gettext("Edit %{singular}", singular: singular)

    case item && item |> resolve_item_data() |> Map.get(:title) do
      title when is_binary(title) and title != "" -> "#{heading}: #{title}"
      _ -> heading
    end
  end

  defp asset_picker(assigns) do
    ~H"""
    <div class="transformer-asset">
      <div class="transformer-asset-label">{@label}</div>
      <div class="transformer-asset-actions">
        <%!-- One segmented group, as in media fields; Remove stays apart since
              it's the one action that discards work. --%>
        <div class="media-field-split">
          <button
            type="button"
            class="media-button"
            phx-click={
              JS.push("pick_asset",
                value: %{dom_id: @item.dom_id, kind: @kind},
                target: @myself
              )
              |> toggle_drawer("##{@kind}-picker")
            }
          >
            {if @kind == "image", do: gettext("Select image"), else: gettext("Select video")}
          </button>
          <%!-- A new file from disk, the same way as dropping one on the card:
              TransformerUploader opens the file dialog and registers it as a
              replacement for this entry. Labelled as in image fields and
              picture blocks. --%>
          <button
            :if={@kind == "image"}
            type="button"
            class="media-button"
            data-pick-replace={@item.dom_id}
            data-pick-kind="images"
          >
            {if @asset, do: gettext("Upload replacement"), else: gettext("Upload")}
          </button>
        </div>
        <button
          :if={@asset}
          type="button"
          class="media-button quiet destructive"
          phx-click={JS.push("clear_asset", value: %{dom_id: @item.dom_id, kind: @kind}, target: @myself)}
        >
          {gettext("Remove")}
        </button>
      </div>
    </div>
    """
  end

  # --- Events ---

  # Grid entries edit in a modal, so "open" is a single entry rather than a set.
  def handle_event("toggle_entry", %{"dom_id" => dom_id}, %{assigns: %{layout: :grid}} = socket) do
    editing = if socket.assigns.editing_dom_id == dom_id, do: nil, else: dom_id
    {:noreply, assign(socket, :editing_dom_id, editing)}
  end

  def handle_event("close_entry", _, socket) do
    {:noreply, assign(socket, :editing_dom_id, nil)}
  end

  def handle_event("toggle_entry", %{"dom_id" => dom_id}, socket) do
    open = socket.assigns.open_entries

    updated =
      if MapSet.member?(open, dom_id) do
        MapSet.delete(open, dom_id)
      else
        MapSet.put(open, dom_id)
      end

    socket = assign(socket, :open_entries, updated)

    # Entries render inside a stream, so assigning open_entries is not enough —
    # LiveView only re-renders a stream item that is re-inserted. Without this
    # the expand toggle changes state the DOM never hears about.
    socket =
      case Enum.find(socket.assigns.items, &(&1.dom_id == dom_id)) do
        nil -> socket
        item -> stream_insert(socket, :transformer_items, stream_entry(item))
      end

    {:noreply, socket}
  end

  def handle_event("add_entry", _, socket) do
    subform = socket.assigns.subform
    entry_data = resolve_parent_entry(socket)
    default_map = build_default(subform, socket.assigns.relation_module, entry_data, nil)
    dom_id = "transformer-item-new-#{System.unique_integer([:positive])}"

    item = new_item(dom_id, default_map)

    {:noreply,
     socket
     |> update(:items, &(&1 ++ [item]))
     |> stream_insert(:transformer_items, stream_entry(item))
     |> notify_relation_change()}
  end

  # The client has sorted the batch by filename and validated it against the
  # configs advertised on the hook element. Placeholders go in immediately so
  # the whole drop is visible — and ordered — before a single byte lands.
  def handle_event("register_batch", %{"files" => files}, socket) when is_list(files) do
    subform = socket.assigns.subform
    relation_module = socket.assigns.relation_module
    entry_data = resolve_parent_entry(socket)

    placeholders =
      files
      |> Enum.map(&build_placeholder(&1, subform, relation_module, entry_data))
      |> Enum.reject(&is_nil/1)

    socket =
      Enum.reduce(placeholders, socket, fn item, acc ->
        acc
        |> update(:items, &(&1 ++ [item]))
        |> stream_insert(:transformer_items, stream_entry(item))
      end)

    {:noreply, socket}
  end

  # Files the browser refused before registering them (wrong type, too large).
  def handle_event("reject_files", %{"files" => files}, socket) when is_list(files) do
    rejected =
      Enum.map(files, fn file ->
        %{filename: to_string(file["filename"]), reason: to_string(file["reason"])}
      end)

    {:noreply, update(socket, :upload_errors, &(&1 ++ rejected))}
  end

  def handle_event("dismiss_upload_errors", _, socket) do
    {:noreply, assign(socket, :upload_errors, [])}
  end

  # A single file dropped on an existing card replaces that card's asset. The
  # card keeps its current asset — and is saved with it — until the upload
  # lands, so a save mid-upload loses nothing. Placeholders can't be replaced;
  # they have nothing to replace yet.
  def handle_event("register_replacement", %{"dom_id" => dom_id, "file" => file}, socket) do
    with %{} = state <- upload_state(file),
         index when is_integer(index) <-
           Enum.find_index(socket.assigns.items, &(&1.dom_id == dom_id && is_nil(&1.pending))) do
      item = Enum.at(socket.assigns.items, index)

      {:noreply,
       socket
       |> drop_uploads([item])
       |> update_item(index, &%{&1 | replacing: state})}
    else
      _ -> {:noreply, socket}
    end
  end

  # The upload is left to finish (or be cancelled from the upload manager);
  # when it lands, nothing is waiting for it, so the card keeps its asset and
  # the delivered file is appended as a new entry instead of being lost.
  def handle_event("cancel_replacement", %{"dom_id" => dom_id}, socket) do
    case Enum.find_index(socket.assigns.items, &(&1.dom_id == dom_id)) do
      nil ->
        {:noreply, socket}

      index ->
        item = Enum.at(socket.assigns.items, index)

        {:noreply,
         socket
         |> maybe_abort_pending_upload(item)
         |> update_item(index, &%{&1 | replacing: nil})}
    end
  end

  # --- Asset selection ---
  #
  # Transformer items live outside the parent changeset, so the regular asset
  # inputs cannot bind to them. The pickers can: they take an arbitrary
  # event_target, and the selection is written into the item exactly the way an
  # upload writes into it.

  def handle_event("pick_asset", %{"dom_id" => dom_id, "kind" => "image"}, socket) do
    relation_module = socket.assigns.relation_module
    image_field = socket.assigns.image_field
    selected = current_asset_id(socket, dom_id, image_field)

    send_update(BrandoAdmin.Components.ImagePicker,
      id: "image-picker",
      config_target: {"image", relation_module, image_field},
      event_target: socket.assigns.myself,
      multi: false,
      selected_images: List.wrap(selected)
    )

    {:noreply, assign(socket, :picking_dom_id, dom_id)}
  end

  def handle_event("pick_asset", %{"dom_id" => dom_id, "kind" => "video"}, socket) do
    video_field = socket.assigns.video_field

    send_update(BrandoAdmin.Components.VideoPicker,
      id: "video-picker",
      config_target: {"video", socket.assigns.relation_module, video_field},
      event_target: socket.assigns.myself,
      pick_context: dom_id,
      multi: false,
      selected_videos: List.wrap(current_asset_id(socket, dom_id, video_field))
    )

    {:noreply, assign(socket, :picking_dom_id, dom_id)}
  end

  def handle_event("clear_asset", %{"dom_id" => dom_id, "kind" => kind}, socket) do
    field = asset_field_for(socket, kind)

    case Enum.find_index(socket.assigns.items, &(&1.dom_id == dom_id)) do
      nil -> {:noreply, socket}
      index -> {:noreply, put_item_asset(socket, index, field, nil)}
    end
  end

  def handle_event("select_image", %{"id" => id}, socket) do
    case Brando.Images.get_image(id) do
      {:ok, image} -> {:noreply, select_asset(socket, socket.assigns.image_field, image)}
      _error -> {:noreply, socket}
    end
  end

  def handle_event("select_video", %{"id" => id}, socket) do
    case Brando.Videos.get_video(id) do
      {:ok, video} -> {:noreply, select_asset(socket, socket.assigns.video_field, video)}
      _error -> {:noreply, socket}
    end
  end

  def handle_event("remove_entry", %{"dom_id" => dom_id}, socket) do
    items = socket.assigns.items

    case Enum.find(items, &(&1.dom_id == dom_id)) do
      nil ->
        {:noreply, socket}

      item ->
        updated_items = Enum.reject(items, &(&1.dom_id == dom_id))

        {:noreply,
         socket
         |> assign(:items, updated_items)
         |> stream_delete(:transformer_items, stream_entry(item))
         |> drop_uploads([item])
         |> notify_relation_change()}
    end
  end

  def handle_event("sort_by_filename", _, socket) do
    items = socket.assigns.items
    image_field = socket.assigns.image_field

    sorted =
      Enum.sort_by(items, fn item ->
        data = resolve_item_data(item)

        if image_field do
          image = Map.get(data, image_field)
          (image && Map.get(image, :path, "")) || ""
        else
          ""
        end
      end)

    {:noreply,
     socket
     |> assign(:items, sorted)
     |> stream(:transformer_items, Enum.map(sorted, &stream_entry/1), reset: true)
     |> notify_relation_change()}
  end

  def handle_event("sequenced_subform", %{"ids" => ids}, socket) do
    items = socket.assigns.items

    # Each ID names the first matching row, even when the client repeats it.
    by_id = Enum.reduce(items, %{}, &Map.put_new(&2, &1.dom_id, &1))
    ordered = for id <- ids, item = by_id[id], do: item

    # Keep omitted rows in order, including any distinct row sharing a named ID.
    named = Map.new(ordered, &{&1.dom_id, &1})
    unnamed = Enum.reject(items, &(named[&1.dom_id] === &1))
    reordered = ordered ++ unnamed

    {:noreply,
     socket
     |> assign(:items, reordered)
     |> stream(:transformer_items, Enum.map(reordered, &stream_entry/1), reset: true)
     |> notify_relation_change()}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  # The hook serializes one field inside one row. Decode the regular form
  # names here so nested maps and repeated array controls keep their shape.
  def handle_event("update_field", %{"field" => field, "params" => params} = event, socket)
      when is_binary(params) do
    case Plug.Conn.Query.decode(params) do
      %{"transformer_item" => %{^field => value}} ->
        handle_event("update_field", event |> Map.delete("params") |> Map.put("value", value), socket)

      _ ->
        {:noreply, socket}
    end
  end

  # Sent by the `Brando.TransformerFields` hook around an entry's inputs. The
  # value is cast here, because saving applies the changes with `change/2`,
  # which doesn't: a size would otherwise reach the database as "large"
  # rather than `:large`. Only the subform's own fields are accepted.
  def handle_event(
        "update_field",
        %{"dom_id" => dom_id, "field" => field, "value" => value},
        socket
      ) do
    items = socket.assigns.items

    with %{name: name} <- editable_field(socket.assigns, field),
         idx when is_integer(idx) <- Enum.find_index(items, &(&1.dom_id == dom_id)) do
      item = Enum.at(items, idx)
      cast = socket.assigns.relation_module |> struct() |> Ecto.Changeset.cast(%{name => value}, [name])
      updated_item = %{item | changes: Map.put(item.changes, name, Ecto.Changeset.get_field(cast, name))}

      {:noreply,
       socket
       |> assign(:items, List.replace_at(items, idx, updated_item))
       |> stream_insert(:transformer_items, stream_entry(updated_item))
       |> notify_relation_change()}
    else
      _ -> {:noreply, socket}
    end
  end

  # --- Video upload events (from MuxUploader/BunnyUploader JS hooks) ---

  def handle_event(
        "get_video_upload_url",
        %{
          "request_ref" => request_ref,
          "filename" => filename,
          "size" => size,
          "mime_type" => mime_type
        },
        socket
      ) do
    user = socket.assigns.current_user
    video_field = socket.assigns.video_field
    relation_module = socket.assigns.relation_module
    video_cfg = socket.assigns.video_cfg

    config_target = Brando.Assets.ConfigTarget.serialize({:video, relation_module, video_field})

    case Brando.Videos.Uploader.initiate_upload(filename, user,
           config: video_cfg,
           config_target: config_target,
           file_meta: %{name: filename, size: size, type: mime_type}
         ) do
      {:ok, %{video: video} = result} ->
        Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.Videos.video_topic(video.id), link: true)
        socket = place_video_upload(socket, request_ref, video)

        {:noreply,
         push_event(
           socket,
           "video_upload_url_ready",
           ProviderVideoUpload.ready_payload(result, user, filename, request_ref)
         )}

      {:error, reason} ->
        message = upload_error_message(reason)

        {:noreply,
         socket
         |> fail_pending_upload(request_ref, message)
         |> push_event("video_upload_url_error", %{
           error: message,
           filename: filename,
           request_ref: request_ref
         })}
    end
  end

  def handle_event("get_video_upload_url", params, socket) do
    {:noreply,
     push_event(socket, "video_upload_url_error", %{
       error: "Invalid video upload request",
       filename: Map.get(params, "filename", ""),
       request_ref: Map.get(params, "request_ref", "")
     })}
  end

  def handle_event("video_upload_complete", params, socket) do
    # Video uploaded to provider. The item was already created in
    # get_video_upload_url. Status updates arrive via PubSub when the webhook
    # fires, so the placeholder can retire here.
    ProviderVideoUpload.complete(ProviderVideoUpload.actor(socket), params)

    {:noreply, clear_pending_upload(socket, Map.get(params, "request_ref"))}
  end

  def handle_event(
        "video_upload_progress",
        %{"request_ref" => request_ref, "percentage" => percentage},
        socket
      ) do
    {:noreply, progress_pending_upload(socket, request_ref, percentage)}
  end

  def handle_event("upload_error", %{"error" => error} = params, socket) do
    # The failed placeholder carries the filename and the reason, so a batch of
    # thirty does not reduce to one anonymous alert.
    {:noreply, fail_pending_upload(socket, Map.get(params, "request_ref"), error)}
  end

  # Catch-all for unused events from child components
  def handle_event("focus", _, socket), do: {:noreply, socket}
  def handle_event("blur", _, socket), do: {:noreply, socket}
  def handle_event("reposition", _, socket), do: {:noreply, socket}

  # Video PubSub updates are routed via live_view/form.ex hooks → update(%{event: "video_updated"})

  # --- Image upload handling ---

  # --- Items ---

  @doc """
  Builds an item, the single definition of its shape. Every construction site
  goes through here: hand-written literals drift, and a missing key surfaces
  as a KeyError from deep inside render rather than anywhere near the cause.

    * `source` - the struct (existing row) or map (unsaved) the entry wraps
    * `changes` - inline field edits, merged over source at save
    * `pending` - upload placeholder state, or nil once the asset lands
    * `replacing` - upload state for a file dropped on an existing entry to
      replace its asset; the entry keeps its asset until it lands
    * `assets` - render-only resolved assets; never merged into save data

  Options: `:is_new` (default `true`), `:pending`, `:replacing` and `:assets`.
  """
  def new_item(dom_id, source, opts \\ []) do
    %{
      dom_id: dom_id,
      source: source,
      changes: %{},
      is_new: Keyword.get(opts, :is_new, true),
      pending: Keyword.get(opts, :pending),
      replacing: Keyword.get(opts, :replacing),
      assets: Keyword.get(opts, :assets, %{})
    }
  end

  @doc """
  Rebuilds an item from a recovered changeset, keeping invalid params as
  inline changes so the user's input survives.

  A saved row keeps the row as source, and the recovered values that differ
  from it are its changes, as an editor's edits are: they stay this editor's
  when another editor's save brings the row again (`entry_saved_elsewhere`).
  Unsaved rows get a plain map as source. Assets for `asset_fields` are
  resolved from the restored foreign keys for display only, as they may
  differ from the saved row's preloads.
  """
  def recovery_item(cs, asset_fields) do
    entry = Ecto.Changeset.apply_changes(cs)

    {source, recovered} =
      cond do
        is_nil(entry.id) ->
          {entry
           |> Map.from_struct()
           |> Map.delete(:__meta__)
           |> Map.reject(fn {_, v} -> match?(%Ecto.Association.NotLoaded{}, v) end), %{}}

        cs.data.id == entry.id ->
          {cs.data, Map.take(entry, Map.keys(cs.changes))}

        true ->
          {entry, %{}}
      end

    # Restored FKs may differ from the saved row's preloaded assets. Resolve
    # those for display without putting asset structs into the save params.
    assets = Map.new(asset_fields, &{&1, row_asset(entry, &1)})

    invalid = Map.new(cs.errors, fn {key, _} -> {key, cs.params && cs.params[to_string(key)]} end)

    new_item("transformer-item-#{entry.id || Ecto.UUID.generate()}", source, is_new: is_nil(entry.id))
    |> Map.put(:changes, Map.merge(recovered, invalid))
    |> Map.put(:assets, assets)
  end

  # The asset a row names in `field`: its preload when that is the one named,
  # otherwise read
  defp row_asset(row, field) do
    assoc = row.__struct__.__schema__(:association, field)
    id = Map.get(row, assoc.owner_key)
    asset = Map.get(row, field)
    if id && match?(%{id: ^id}, asset), do: asset, else: id && Brando.Repo.get(assoc.related, id)
  end

  defp new_item_dom_id, do: "transformer-item-new-#{System.unique_integer([:positive])}"

  # What an item's card draws: a save that changed none of it leaves the
  # card as it is (`entry_saved_elsewhere`).
  defp drawn(item, fields),
    do: {item.dom_id, Map.take(resolve_item_data(item), fields), item.assets, item.pending, item.replacing}

  # The listing is drawn again only when another editor's save changed what
  # it draws: a save of other fields (a title) leaves the cards as they are,
  # and with them what the browser put on a card (a drop highlight, a drag
  # in progress). The Form gets the list either way, as it rebuilt its
  # entry on the save, without this editor's unsaved rows; its recovery copy
  # is out of date only when the items hold some (`edited?`).
  defp redraw_taken(socket, true = _redraw?, edited?),
    do:
      socket
      |> stream(:transformer_items, Enum.map(socket.assigns.items, &stream_entry/1), reset: true)
      |> notify_relation_change(edited?)

  defp redraw_taken(socket, false, edited?), do: send_relation_change(socket, edited?)

  # The item as its saved row. The assets it shows stay as they are: the row
  # may come without them preloaded.
  defp saved_item(item, row, asset_fields) do
    data = resolve_item_data(item)
    assets = Map.new(asset_fields, &{&1, resolve_asset(item, data, &1)})
    %{item | source: row, is_new: false, assets: assets}
  end

  # The item with only the changes it holds unsaved: a value its source
  # holds already was saved (the changes stay after a save, `saved_item/3`).
  defp unsaved_item(%{is_new: true} = item), do: item

  defp unsaved_item(item),
    do: %{item | changes: Map.reject(item.changes, fn {key, value} -> Map.get(item.source, key) == value end)}

  # The assets an item shows that this editor picked or uploaded and has
  # not saved.
  defp own_assets(item, asset_fields) do
    for field <- asset_fields, Map.has_key?(item.changes, :"#{field}_id"), into: %{} do
      {field, Map.get(item.assets, field)}
    end
  end

  # The items as the rows written for them, each with its written row (nil
  # for an item not sent), and whether every row written is one: none
  # change when a row doesn't line up with what was sent.
  defp written_items(%{items: items, sent_dom_ids: sent, asset_fields: asset_fields}, written) do
    saved = if length(written) == length(sent), do: Map.new(Enum.zip(sent, written)), else: %{}

    lined_up? =
      Enum.all?(items, fn item ->
        case Map.fetch(saved, item.dom_id) do
          {:ok, row} -> item.is_new or row.id == item.source.id
          :error -> true
        end
      end)

    if lined_up?,
      do:
        {Enum.map(items, fn item ->
           case Map.fetch(saved, item.dom_id) do
             {:ok, row} -> {saved_item(item, row, asset_fields), row}
             :error -> {item, nil}
           end
         end), map_size(saved) == length(written)},
      else: {Enum.map(items, &{&1, nil}), false}
  end

  # The item as its written row, stored as the row read back with its id
  # (`read`): another editor's save can have changed it after this save sent
  # its rows. A change it holds that is the written value, where the row
  # read back has another, was saved before and left alone by this save:
  # the other editor's value is newer. So is an asset the row read back
  # names in place of the written one, unless the item holds one picked
  # since.
  defp read_back({item, nil}, _read, _asset_fields), do: item

  defp read_back({item, written}, read, asset_fields) do
    case Map.fetch(read, written.id) do
      {:ok, row} ->
        changes =
          Map.reject(item.changes, fn {key, value} ->
            Map.get(written, key) == value and Map.get(row, key) != value
          end)

        assets =
          for field <- asset_fields,
              key = row.__struct__.__schema__(:association, field).owner_key,
              Map.get(row, key) != Map.get(written, key) and not Map.has_key?(changes, key),
              into: item.assets,
              do: {field, row_asset(row, field)}

        %{item | source: row, changes: changes, assets: assets}

      :error ->
        item
    end
  end

  # The items on the saved rows of another editor's save
  # (`entry_saved_elsewhere`)
  defp take_saved_rows(socket, rows) do
    %{items: items, base_ids: base, asset_fields: asset_fields} = socket.assigns
    rows = Enum.sort_by(rows, &Map.get(&1, :sequence))
    items = Enum.map(items, &unsaved_item/1)
    by_held_id = Map.new(for item <- items, not item.is_new, do: {item.source.id, item})
    by_id = Map.new(rows, &{&1.id, &1})

    taken =
      Enum.map(saved_order(items, base, rows), fn id ->
        row = Map.fetch!(by_id, id)
        fresh = recovery_item(change(row, %{}), asset_fields)

        case Map.fetch(by_held_id, id) do
          {:ok, item} -> %{item | source: row, assets: Map.merge(fresh.assets, own_assets(item, asset_fields))}
          :error -> fresh
        end
      end)

    dropped = Enum.reject(items, &(&1.is_new or Map.has_key?(by_id, &1.source.id)))
    items = with_own_new_items(taken, items)
    shown = MapSet.new(items, & &1.dom_id)
    fields = socket.assigns.relation_module.__schema__(:fields)
    redraw? = Enum.map(items, &drawn(&1, fields)) != Enum.map(socket.assigns.items, &drawn(&1, fields))

    socket
    |> drop_uploads(dropped)
    |> assign(:items, items)
    |> assign(:base_ids, Enum.map(rows, & &1.id))
    |> update(:open_entries, &MapSet.intersection(&1, shown))
    |> update(:editing_dom_id, &if(MapSet.member?(shown, &1), do: &1))
    |> update(:picking_dom_id, &if(MapSet.member?(shown, &1), do: &1))
    |> redraw_taken(redraw?, unsaved_rows?(items, rows))
  end

  # Whether the items differ from the saved rows: a row added, removed,
  # moved, changed or with an upload in progress
  defp unsaved_rows?(items, rows) do
    Enum.any?(items, &(&1.is_new or &1.replacing != nil or unsaved_item(&1).changes != %{})) or
      Enum.map(items, & &1.source.id) != Enum.map(rows, & &1.id)
  end

  defp row_ids(rows), do: MapSet.new(rows, & &1.id)

  # The rows the items are built on (`entry_saved_elsewhere`): the saved
  # ones, once every row lined up
  defp put_base_ids(socket, true = _taken?, rows), do: assign(socket, :base_ids, Enum.map(rows, & &1.id))
  defp put_base_ids(socket, false = _taken?, _rows), do: socket

  # The saved rows the items are built on: a recovered copy's items can
  # differ from them (`entry_saved_elsewhere`)
  defp base_ids(rows, _items) when is_list(rows), do: Enum.map(rows, & &1.id)
  defp base_ids(_rows, items), do: for(item <- items, not item.is_new, do: item.source.id)

  # The ids of the saved rows the items take, in order: less the rows this
  # editor removed (from `base`, the rows the items were built on), in its
  # order if it reordered them, with the rows only the save has after the
  # row they follow there.
  defp saved_order(items, base, rows) do
    saved_ids = Enum.map(rows, & &1.id)
    held = for item <- items, not item.is_new, do: item.source.id
    removed = base -- held

    if Enum.filter(held, &(&1 in base)) == Enum.filter(base, &(&1 in held)) do
      Enum.reject(saved_ids, &(&1 in removed))
    else
      held
      |> Enum.filter(&(&1 in saved_ids))
      |> insert_after_predecessors(Enum.reject(saved_ids, &(&1 in held or &1 in removed)), saved_ids)
    end
  end

  # The rows this editor added, among the taken rows, each after the item it
  # followed here.
  defp with_own_new_items(taken, items) do
    own_new = Enum.filter(items, & &1.is_new)
    by_dom_id = Map.new(taken ++ own_new, &{&1.dom_id, &1})

    taken
    |> Enum.map(& &1.dom_id)
    |> insert_after_predecessors(Enum.map(own_new, & &1.dom_id), Enum.map(items, & &1.dom_id))
    |> Enum.map(&Map.fetch!(by_dom_id, &1))
  end

  # `list` with each of `added` placed after its nearest predecessor in
  # `order` that `list` holds (first when none), and after the entries
  # right behind it that `order` doesn't have: the other editor's.
  defp insert_after_predecessors(list, added, order) do
    known = MapSet.new(order)

    Enum.reduce(added, list, fn key, acc ->
      predecessor = order |> Enum.take_while(&(&1 != key)) |> Enum.reverse() |> Enum.find(&(&1 in acc))
      start = if predecessor, do: Enum.find_index(acc, &(&1 == predecessor)) + 1, else: 0
      {head, tail} = Enum.split(acc, start)
      {passed, rest} = Enum.split_while(tail, &(not MapSet.member?(known, &1)))
      head ++ passed ++ [key | rest]
    end)
  end

  # --- Placeholder helpers ---

  @doc """
  Builds a placeholder item for a dropped file, or `nil` when the file
  description cannot be tracked safely.

  A placeholder is an ordinary item carrying a `pending` map. It renders as a
  queued card, is skipped at save time, and becomes a real item the moment its
  asset id lands — the position it was given on drop never changes.
  """
  def build_placeholder(file, subform, relation_module, entry_data) do
    case upload_state(file) do
      nil ->
        nil

      state ->
        new_item("transformer-item-pending-#{state.ref}", build_default(subform, relation_module, entry_data, nil),
          pending: state
        )
    end
  end

  # The upload state a placeholder or a replacement carries while its file
  # travels. nil for anything that couldn't safely be tracked.
  defp upload_state(%{"ref" => ref, "filename" => filename} = file) when is_binary(ref) and is_binary(filename) do
    if valid_ref?(ref) do
      %{
        ref: ref,
        filename: filename,
        size: parse_size(Map.get(file, "size")),
        kind: if(Map.get(file, "kind") == "video", do: :video, else: :image),
        status: :waiting,
        progress: 0,
        error: nil
      }
    end
  end

  defp upload_state(_file), do: nil

  # Same charset as Brando.Uploads.AssetIntent — this reaches the DOM as an id.
  defp valid_ref?(ref), do: Regex.match?(~r/^[A-Za-z0-9_-]{1,64}$/, ref)

  defp parse_size(size) when is_integer(size), do: size
  defp parse_size(_), do: nil

  # What a `listing:` component receives as `entry`.
  #
  # An unsaved item carries a plain map as its source, because that map is what
  # `put_assoc` casts at save time — but a listing component should never have to
  # know that. It always gets a struct of the related schema, with the resolved
  # assets attached, so `entry.image` works the same for a row loaded from the
  # database and a file dropped a second ago.
  defp listing_entry(data, relation_module, assets) do
    entry = item_struct(data, relation_module)

    Enum.reduce(assets, entry, fn
      {nil, _asset}, acc -> acc
      {field, asset}, acc -> Map.put(acc, field, asset)
    end)
  end

  defp item_struct(data, _relation_module) when is_struct(data), do: data
  defp item_struct(data, relation_module), do: struct(relation_module, data)

  # An item's asset can come from three places: a preloaded association on an
  # existing row, an upload delivery, or a picker selection. The last two land in
  # `assets`, which therefore wins — including when it holds an explicit nil from
  # a cleared field.
  defp resolve_asset(item, data, field) do
    case Map.fetch(item.assets, field) do
      {:ok, asset} -> asset
      :error -> Map.get(data, field)
    end
  end

  defp asset_field_for(socket, "image"), do: socket.assigns.image_field
  defp asset_field_for(socket, "video"), do: socket.assigns.video_field

  defp current_asset_id(socket, dom_id, field) do
    socket.assigns.items
    |> Enum.find(&(&1.dom_id == dom_id))
    |> case do
      nil -> nil
      item -> item |> resolve_item_data() |> Map.get(:"#{field}_id")
    end
  end

  # A picked asset lands on the item the same way an uploaded one does, so both
  # routes converge on one shape at save time.
  defp select_asset(socket, nil, _asset), do: socket

  defp select_asset(%{assigns: %{picking_dom_id: nil}} = socket, _field, _asset), do: socket

  defp select_asset(socket, field, asset) do
    dom_id = socket.assigns.picking_dom_id

    case Enum.find_index(socket.assigns.items, &(&1.dom_id == dom_id)) do
      nil -> assign(socket, :picking_dom_id, nil)
      index -> socket |> put_item_asset(index, field, asset) |> assign(:picking_dom_id, nil)
    end
  end

  defp put_item_asset(socket, index, field, asset) do
    socket
    |> do_put_item_asset(index, field, asset)
    |> notify_relation_change()
  end

  # The listing shows `assets`, and the id goes into `changes`. An existing
  # row's source is the persisted struct the save diffs against
  # (`change(source, changes)`) — writing the new id into it as well made the
  # change invisible and the save a no-op, so the asset was never replaced. New
  # entries are plain maps merged at save, so they take it directly.
  defp do_put_item_asset(socket, index, field, asset) do
    update_item(socket, index, fn item ->
      id = asset && asset.id
      key = :"#{field}_id"

      %{
        item
        | source: if(item.is_new, do: Map.put(item.source, key, id), else: item.source),
          changes: Map.put(item.changes, key, id),
          assets: Map.put(item.assets, field, asset)
      }
    end)
  end

  # The Video row exists now, but the transfer is what takes time — the
  # placeholder keeps its progress bar until the browser reports success.
  defp place_video_upload(socket, request_ref, video) do
    video_field = socket.assigns.video_field
    relation_module = socket.assigns.relation_module
    subform = socket.assigns.subform
    entry_data = resolve_parent_entry(socket)

    video_id_key = :"#{video_field}_id"

    case find_upload(socket.assigns.items, request_ref) do
      {index, :replacing} ->
        socket
        |> do_put_item_asset(index, video_field, video)
        |> clear_other_asset(index, video_field)
        |> update_item(index, &%{&1 | replacing: %{&1.replacing | status: :uploading}})

      nil ->
        default_map =
          subform
          |> build_default(relation_module, entry_data, nil)
          |> Map.put(video_id_key, video.id)

        item = new_item(new_item_dom_id(), default_map)

        socket
        |> update(:items, &(&1 ++ [item]))
        |> stream_insert(:transformer_items, stream_entry(item))

      {index, :pending} ->
        update_item(socket, index, fn item ->
          %{
            item
            | source: Map.put(item.source, video_id_key, video.id),
              pending: %{item.pending | status: :uploading}
          }
        end)
    end
  end

  # Where an upload's ref is waited on: a placeholder of its own, or an existing
  # entry the file was dropped on to replace its asset.
  defp find_upload(_items, nil), do: nil

  defp find_upload(items, ref) do
    Enum.find_value(Enum.with_index(items), fn {item, index} ->
      cond do
        match?(%{ref: ^ref}, item.pending) -> {index, :pending}
        match?(%{ref: ^ref}, Map.get(item, :replacing)) -> {index, :replacing}
        true -> nil
      end
    end)
  end

  defp resolve_replacement(socket, index, asset_field, asset) do
    socket
    |> do_put_item_asset(index, asset_field, asset)
    |> clear_other_asset(index, asset_field)
    |> update_item(index, &%{&1 | replacing: nil})
    |> notify_relation_change()
  end

  # An entry holds an image or a video. Dropping one kind on an entry of the
  # other swaps it, rather than leaving both set.
  defp clear_other_asset(socket, index, asset_field) do
    other =
      case asset_field do
        field when field == socket.assigns.image_field -> socket.assigns.video_field
        _ -> socket.assigns.image_field
      end

    item = Enum.at(socket.assigns.items, index)

    if other && item |> resolve_item_data() |> Map.get(:"#{other}_id") do
      do_put_item_asset(socket, index, other, nil)
    else
      socket
    end
  end

  defp update_item(socket, index, fun) do
    items = socket.assigns.items
    updated_item = items |> Enum.at(index) |> fun.()

    socket
    |> assign(:items, List.replace_at(items, index, updated_item))
    |> stream_insert(:transformer_items, stream_entry(updated_item))
  end

  defp resolve_pending_item(socket, index, asset_field, asset) do
    socket
    |> do_resolve_pending_item(index, asset_field, asset)
    |> notify_relation_change()
  end

  defp do_resolve_pending_item(socket, index, asset_field, asset) do
    update_item(socket, index, fn item ->
      %{
        item
        | source: Map.put(item.source, :"#{asset_field}_id", asset.id),
          assets: Map.put(item.assets, asset_field, asset),
          pending: nil
      }
    end)
  end

  defp clear_pending_upload(socket, ref) do
    case find_upload(socket.assigns.items, ref) do
      nil -> socket
      {index, key} -> update_item(socket, index, &Map.put(&1, key, nil))
    end
  end

  defp progress_pending_upload(socket, ref, percentage) do
    case find_upload(socket.assigns.items, ref) do
      nil ->
        socket

      {index, key} ->
        update_item(socket, index, fn item ->
          Map.update!(item, key, &%{&1 | status: :uploading, progress: clamp(percentage)})
        end)
    end
  end

  # A failed replacement leaves the entry as it was, so the failure is a toast
  # rather than a failed card.
  defp fail_pending_upload(socket, ref, message) do
    case find_upload(socket.assigns.items, ref) do
      nil ->
        alert_upload_failure(socket, message)

      {index, :pending} ->
        mark_failed(socket, index, message)

      {index, :replacing} ->
        socket
        |> update_item(index, &%{&1 | replacing: nil})
        |> alert_upload_failure(message)
    end
  end

  defp mark_failed(socket, index, message) do
    update_item(socket, index, fn item ->
      %{item | pending: %{item.pending | status: :error, error: message}}
    end)
  end

  # No placeholder to attach the failure to — fall back to a toast rather than
  # letting it disappear.
  defp alert_upload_failure(socket, message) do
    push_event(socket, "b:alert", %{
      title: gettext("Upload failed"),
      message: message,
      type: "error"
    })
  end

  defp maybe_abort_pending_upload(socket, %{pending: %{ref: ref}}) do
    push_event(socket, "transformer:abort_upload", %{ref: ref})
  end

  defp maybe_abort_pending_upload(socket, %{replacing: %{ref: ref}}) do
    push_event(socket, "transformer:abort_upload", %{ref: ref})
  end

  defp maybe_abort_pending_upload(socket, _item), do: socket

  # Cards that stop waiting for their upload: removed by the editor or by
  # another editor's save (`entry_saved_elsewhere`), given a second file, or
  # rebuilt from a restored recovery copy. The upload stops, and if it lands
  # anyway, it adds no row (`deliver/5`).
  defp drop_uploads(socket, items) do
    for item <- items, %{ref: ref} <- [item.pending, Map.get(item, :replacing)], reduce: socket do
      acc -> acc |> maybe_abort_pending_upload(item) |> update(:dropped_refs, &MapSet.put(&1, ref))
    end
  end

  # The field an `update_field` may change: one of the subform's inputs, and
  # not an asset (those have their own picker).
  defp editable_field(assigns, field) do
    skip = [assigns.image_field, assigns.video_field]

    Enum.find(assigns.subform.sub_fields, fn input ->
      to_string(input.name) == field and input.name not in skip and input.type not in [:image, :video]
    end)
  end

  # The transformer deliberately keeps its items out of the parent changeset
  # until save — but live preview renders from the form's entry, so without this
  # it shows the relation as it was on mount. Push the current list whenever the
  # list itself changes (order, membership, fields, assets); not on progress ticks.
  # Recovery also needs this signal: transformer rows live outside the main form.
  defp notify_relation_change(socket, draft_dirty? \\ true),
    do: socket |> restream_listing_context() |> send_relation_change(draft_dirty?)

  defp send_relation_change(socket, draft_dirty?) do
    form_id = socket.assigns[:form_id]

    if form_id do
      send_update(BrandoAdmin.Components.Form,
        id: form_id,
        event: "update_entry_relation",
        path: [socket.assigns.relation_key],
        draft_dirty: draft_dirty?,
        updated_relation: relation_entries(socket)
      )
    end

    socket
  end

  # A listing that reads its neighbours (`listing_context`) is stale as soon as
  # any entry changes, and LiveView only re-renders a stream entry that is
  # inserted again — so put them all back.
  defp restream_listing_context(%{assigns: %{subform: %{listing_context: true}, items: items}} = socket) do
    stream(socket, :transformer_items, Enum.map(items, &stream_entry/1), reset: true)
  end

  defp restream_listing_context(socket), do: socket

  # Placeholders carry no asset yet, so they would render as holes in the
  # preview. They are excluded here for the same reason they are at save time.
  defp relation_entries(socket) do
    image_field = socket.assigns.image_field
    video_field = socket.assigns.video_field
    relation_module = socket.assigns.relation_module

    socket.assigns.items
    |> Enum.reject(& &1.pending)
    |> Enum.with_index()
    |> Enum.map(fn {item, index} ->
      data = resolve_item_data(item)

      data
      |> listing_entry(relation_module, [
        {image_field, image_field && resolve_asset(item, data, image_field)},
        {video_field, video_field && resolve_asset(item, data, video_field)}
      ])
      |> Map.put(:sequence, index)
    end)
  end

  defp maybe_warn_about_pending(socket, []), do: socket

  defp maybe_warn_about_pending(socket, pending) do
    push_event(socket, "b:alert", %{
      title: gettext("Uploads still running"),
      message: gettext("%{count} upload(s) had not finished and were not saved.", count: length(pending)),
      type: "warning"
    })
  end

  defp clamp(percentage) when is_number(percentage), do: percentage |> max(0) |> min(100) |> round()
  defp clamp(_), do: 0

  defp pending_status_label(%{status: :waiting}), do: gettext("Waiting…")
  defp pending_status_label(%{status: :uploading, progress: progress}), do: "#{progress}%"
  defp pending_status_label(_pending), do: gettext("Uploading…")

  defp replacing_status_label(%{status: :uploading, progress: progress}) when progress > 0, do: "#{progress}%"
  defp replacing_status_label(_replacing), do: gettext("Replacing…")

  # Delegated rather than duplicated: `Brando.Uploads` owns the text, because
  # the picker and the video drawer report the same failures on the same
  # channel. It also gives a fixed string for every error atom, so none reaches
  # an editor raw through `to_string/1` (as `provider_not_configured` would).
  defp upload_error_message(reason), do: Brando.Uploads.video_upload_error_message(reason)

  # --- Helpers ---

  defp resolve_item_data(%{source: source, changes: changes, is_new: false}) do
    struct(source.__struct__, Map.merge(Map.from_struct(source), changes))
  end

  defp resolve_item_data(%{source: source, changes: changes, is_new: true}) do
    Map.merge(source, changes)
  end

  defp resolve_parent_entry(socket) do
    changeset = socket.assigns.field.form.source
    Ecto.Changeset.apply_changes(changeset)
  end

  defp append_video_item(socket, video), do: append_asset_item(socket, socket.assigns.video_field, video)

  defp append_image_item(socket, image), do: append_asset_item(socket, socket.assigns.image_field, image)

  # A delivery with no placeholder to fill — an upload the batch never
  # registered. Append it rather than dropping the asset on the floor.
  defp append_asset_item(socket, nil, _asset), do: socket

  defp append_asset_item(socket, asset_field, asset) do
    default_map =
      socket.assigns.subform
      |> build_default(
        socket.assigns.relation_module,
        resolve_parent_entry(socket),
        asset
      )
      |> Map.put(:"#{asset_field}_id", asset.id)

    item = new_item(new_item_dom_id(), default_map)

    socket
    |> update(:items, &(&1 ++ [item]))
    |> stream_insert(:transformer_items, stream_entry(item))
    |> notify_relation_change()
  end

  @doc """
  Returns the insertable params map for a new item from the subform's
  `default`: nothing (the relation's struct defaults), a map or struct, or a
  2-arity function called with the parent entry and the item's asset.
  """
  def build_default(%{default: nil}, relation_module, _entry, _asset) do
    relation_module
    |> struct()
    |> to_insertable_map()
  end

  def build_default(%{default: default}, relation_module, entry, asset) when is_function(default, 2) do
    default
    |> then(& &1.(entry, asset))
    |> to_insertable_map()
    |> atom_keys(relation_module)
  end

  def build_default(%{default: default}, relation_module, _entry, _asset) do
    default
    |> to_insertable_map()
    |> atom_keys(relation_module)
  end

  # A Blueprint `default` may have string keys, as params do. The new row is
  # shown with `struct/2`, which drops them, and saved with `put_assoc`, which
  # raises on them, so they become the schema's field names; an atom key wins.
  defp atom_keys(map, relation_module) do
    fields = relation_module |> struct() |> Map.keys() |> Map.new(&{to_string(&1), &1})
    {strings, atoms} = Map.split_with(map, fn {key, _} -> is_binary(key) end)
    from_strings = for {key, value} <- strings, field = fields[key], into: %{}, do: {field, value}
    Map.merge(from_strings, atoms)
  end

  defp to_insertable_map(%{__struct__: _} = struct) do
    struct
    |> Map.from_struct()
    |> Map.drop([:__meta__, :id])
    |> Enum.reject(fn {_k, v} -> match?(%Ecto.Association.NotLoaded{}, v) end)
    |> Map.new()
  end

  defp to_insertable_map(map) when is_map(map), do: map

  defp to_insertable_map(default) do
    raise ArgumentError,
          "Blueprint transformer default must return a map or struct, got: #{inspect(default)}"
  end

  defp video_uploader_hook(:mux), do: "Brando.MuxUploader"
  defp video_uploader_hook(:bunny), do: "Brando.BunnyUploader"
  defp video_uploader_hook(:cloudflare), do: "Brando.CloudflareUploader"
  defp video_uploader_hook(:vimeo), do: "Brando.VimeoUploader"
  defp video_uploader_hook(_strategy), do: nil

  defp provider_strategy?(strategy), do: not is_nil(video_uploader_hook(strategy))

  # How the drop-zone hook should route video files: straight to the provider
  # hook, into the sticky UploadManager, or nowhere at all.
  defp video_mode(nil, _available?, _strategy), do: "none"
  defp video_mode(_field, false, _strategy), do: "none"

  defp video_mode(_field, _available?, strategy) do
    if provider_strategy?(strategy), do: "provider", else: "manager"
  end

  defp image_accept, do: Enum.join(@image_extensions, ",")
  defp video_accept, do: Enum.join(@video_extensions, ",")

  defp video_thumbnail_url(%Brando.Videos.Video{type: :mux} = video) do
    case Brando.Videos.Helpers.cover_image(video) do
      nil ->
        if url = Brando.Videos.Helpers.provider_thumbnail_url(video),
          do: url <> "?width=120&height=120&fit_mode=smartcrop"

      image ->
        Brando.Utils.img_url(image, :thumb, prefix: Brando.Utils.media_url())
    end
  end

  defp video_thumbnail_url(%Brando.Videos.Video{} = video), do: Brando.Videos.Helpers.thumbnail_url(video)

  defp video_thumbnail_url(%{thumbnail: %Brando.Images.Image{} = thumb}) do
    Brando.Utils.img_url(thumb, :thumb, prefix: Brando.Utils.media_url())
  end

  defp video_thumbnail_url(_), do: nil
end
