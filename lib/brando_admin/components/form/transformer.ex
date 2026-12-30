defmodule BrandoAdmin.Components.Form.Transformer do
  @moduledoc """
  Stream-based transformer component for managing has_many associations
  with bulk media uploads (images and/or videos).

  Its cards are the form's rows (`BrandoAdmin.Components.Form.Rows`), drawn as
  a LiveView stream. It keeps no rows of its own: what an editor does to a card
  goes to the form by the row's key (`EntryRows.edit/3`), and the form's next
  render brings the rows back, a colleague's changes among them. Only the
  cards of uploads still running are the component's (`:waiting`,
  `:replacing`). They are in no document, preview or save until the file lands.

  ## Uploads

  A file is told by the `ref` its browser gave it. Whichever way it travels,
  the upload manager or straight to a provider, it changes a row once, when it
  has arrived (`deliver/4`):

  | The file | Kept in | Arrives | Fails | Its card is removed, or gets another file |
  | --- | --- | --- | --- | --- |
  | has a card and no row | `:waiting` | adds the card's row, named by the ref (`EntryRows.upload_key/1`), after the row before it | the card says so | dropped |
  | has arrived, and its row isn't drawn yet | `:waiting`, with the row's `:key` | nothing | nothing | the row goes |
  | replaces the asset of a card's row | `:replacing`, by the row's name, with what the card showed then | the row gets it if it still shows that. Otherwise it is dropped, and stays in the library | the row keeps what it has, and an alert says so | dropped |
  | is dropped | the entry's document | nothing | an alert | |
  | is unknown: the form has mounted again | nowhere | the row that travels with it (`row_key`) gets it. If that is gone, it stays in the library. Without one it adds a row | an alert | |

  The editor is told of a file that stays in the library (`left_in_library/2`).
  An image the library had already, chosen over the upload, takes its place in a
  card that still shows it.

  A row's name is the same before and after its first save, its key is not
  (`SubformHelpers.row_name/1`).

  ## Styles

  Supports three transformer styles:
  - `{:transformer, :image_field}` — image-only (backward compatible)
  - `{:transformer, [:image_field]}` — image-only (list syntax)
  - `{:transformer, [:image_field, :video_field]}` — mixed media
  """
  use BrandoAdmin, :live_component

  alias Brando.EditSession.Rows, as: Registers
  alias BrandoAdmin.Components.Assets.ProviderVideoUpload
  alias BrandoAdmin.Components.Content
  alias BrandoAdmin.Components.Form.EntryRows
  alias BrandoAdmin.Components.Form.Input.Gallery.Media
  alias BrandoAdmin.Components.Form.Input.SubformHelpers
  alias BrandoAdmin.Components.Form.Primitives
  alias BrandoAdmin.Components.Form.Subform
  alias BrandoAdmin.Components.Form.Visibility
  alias BrandoAdmin.LiveView.Form.ProcessingWatch
  alias Ecto.Changeset

  use Gettext, backend: Brando.Gettext

  @image_extensions ~w(.jpg .jpeg .png .gif .webp .svg)
  @video_extensions ~w(.mp4 .webm .mov .avi .ogv)

  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized?, false)
     |> assign(:items, [])
     |> assign(:waiting, [])
     |> assign(:replacing, %{})
     |> assign(:cancelled_refs, MapSet.new())
     |> assign(:media, %{})
     |> assign(:open_entries, MapSet.new())
     |> assign(:picking_dom_id, nil)
     |> assign(:editing_dom_id, nil)
     |> assign(:upload_errors, [])}
  end

  # --- Update handlers ---

  # The rows were replaced (a recovery copy, a revision), and with them what
  # the uploads were for
  def update(%{event: "drop_uploads"}, socket), do: {:ok, socket |> drop_uploads(socket.assigns.items) |> redraw()}

  # Placeholders have no asset yet, so they are not saved. Saving mid batch
  # keeps everything already delivered and leaves the rest uploading —
  # dropping them silently would look like data loss, so say so.
  def update(%{event: "saving"}, socket), do: {:ok, maybe_warn_about_pending(socket, socket.assigns.waiting)}

  # A card shows its asset's new copy: edited, or processed. This is what swaps
  # the "Processing" card for the real thumbnail.
  def update(%{event: event, image: image}, socket) when event in ["image_updated", "image_processed"],
    do: {:ok, socket |> keep_media(image) |> redraw()}

  def update(%{event: event, video: video}, socket) when event in ["video_updated", "video_processed"],
    do: {:ok, socket |> keep_media(video) |> redraw()}

  # A video uploaded in the picker goes to the row it was uploaded for
  # (`pick_context`), if the row still shows what it showed then; the editor
  # may have opened the picker for another row meanwhile.
  def update(%{event: "select_video", id: id, pick_context: dom_id} = assigns, socket) when is_binary(dom_id) do
    field = socket.assigns.video_field
    shown = current_asset_id(socket, dom_id, field)

    with true <- Brando.Uploads.AssetIntent.current_selection?(assigns[:expected_asset_id], shown),
         %{} = item <- find_item(socket, dom_id),
         {:ok, video} <- Brando.Videos.get_video(id) do
      socket = put_item_asset(socket, item, field, video)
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
  def update(%{event: "upload_complete", asset: %Brando.Videos.Video{} = video} = assigns, socket),
    do: {:ok, socket |> deliver(assigns, socket.assigns.video_field, video) |> elem(1)}

  def update(%{event: "upload_complete", asset: %Brando.Images.Image{} = image} = assigns, socket),
    do: {:ok, socket |> deliver(assigns, socket.assigns.image_field, image) |> elem(1)}

  def update(assigns, socket) do
    read_generation = socket.assigns[:read_generation]
    socket = assign(socket, assigns)

    if socket.assigns.initialized? do
      {:ok, socket |> redraw() |> redraw_for_reads(read_generation)}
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

  # An upload fills the placeholder it was registered under, or replaces the
  # asset of the card it was dropped on. After a remount neither is here any
  # more: the row an upload adds is named by its ref, and the one it replaces
  # an asset in travels with it (`row_key`). Whether the card has been removed
  # since is in the entry's document, where `drop_uploads/2` put it. Returns
  # why the file is in no row, nil when nothing keeps it out, and the socket.
  defp deliver(socket, _, nil, _), do: {nil, socket}

  # The library had the file already, and its image takes the upload's place in
  # the card that still shows the upload ("Use existing" in the upload manager)
  defp deliver(socket, %{expected_asset_id: uploaded} = delivery, asset_field, asset) when not is_nil(uploaded) do
    item = find_row(socket, delivery[:row_key] || EntryRows.upload_key(delivery[:ref]))
    shown = item && Map.get(item.entry, :"#{asset_field}_id")

    if item && Brando.Uploads.AssetIntent.current_selection?(uploaded, shown),
      do: {nil, socket |> keep_media(asset) |> put_replacement(item.key, delivery[:ref], asset_field, asset)},
      else: {nil, socket}
  end

  defp deliver(socket, delivery, asset_field, asset) do
    socket = keep_media(socket, asset)
    ref = delivery[:ref]

    case find_upload(socket, ref) do
      {:pending, upload} ->
        {nil, add_upload_row(socket, upload, asset_field, asset)}

      {:replacing, name} ->
        shown? = shown_assets(socket, find_row(socket, name)) == socket.assigns.replacing[name].shown
        socket = socket |> stop_replacing(name) |> redraw()

        # Dropped, as its browser can deliver it again after a remount
        if shown?,
          do: {nil, put_replacement(socket, name, ref, asset_field, asset)},
          else: socket |> edit_rows([{:drop_upload, ref}]) |> left_in_library(:changed)

      nil ->
        deliver_unknown(socket, delivery, asset_field, asset)
    end
  end

  defp deliver_unknown(%{assigns: assigns} = socket, delivery, asset_field, asset) do
    ref = delivery[:ref]
    row_key = if ref not in assigns.cancelled_refs, do: delivery[:row_key]

    cond do
      row_key && find_row(socket, row_key) ->
        {nil, put_replacement(socket, row_key, ref, asset_field, asset)}

      row_key ->
        left_in_library(socket, :gone)

      # A page from before an upgrade doesn't say which row its video is
      # for, and that version put the video in the row at once
      match?(%Brando.Videos.Video{}, asset) and held?(socket, asset_field, asset) ->
        {nil, socket}

      true ->
        {nil, append_asset_row(socket, ref, asset_field, asset)}
    end
  end

  defp left_in_library(socket, why) do
    message =
      case why do
        :gone ->
          gettext("The upload is in the library. Its row was removed while it uploaded, so it was not added to the form.")

        :changed ->
          gettext(
            "The upload is in the library. Its card was changed while it uploaded, so it was not added to the form."
          )
      end

    {message, push_event(socket, "b:toast", %{level: :error, message: message})}
  end

  defp held?(socket, field, %{id: id}), do: Enum.any?(socket.assigns.items, &(Map.get(&1.entry, :"#{field}_id") == id))

  # --- Initialization ---

  defp initialize(socket) do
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

    socket =
      socket
      |> assign(:initialized?, true)
      |> assign(:relation_key, subform.name)
      |> assign(:image_field, image_field)
      |> assign(:video_field, video_field)
      |> assign(:image_cfg, image_cfg)
      |> assign(:video_cfg, video_cfg)
      |> assign(:asset_fields, asset_fields)
      |> assign(:relation_module, relation_module)
      |> assign(:sequenced?, sequenced?(relation, relation_module))
      |> assign(:upload_strategy, upload_strategy)
      |> assign(:video_upload_available?, video_upload_available?)
      |> assign(:add_entry?, Map.get(subform, :add_entry, true))
      |> assign(:layout, if(subform.listing, do: Map.get(subform, :layout, :list), else: :list))
      |> assign(:image_max_size, image_max_size)
      |> assign(:video_max_size, video_max_size(video_cfg))
      |> stream_configure(:transformer_items, dom_id: & &1.id)

    items = cards(socket)

    {:ok,
     socket
     |> assign(:items, items)
     |> stream(:transformer_items, Enum.map(items, &stream_entry/1))
     |> watch_processing()}
  end

  # --- Cards ---

  # The form's rows as cards, each with the upload that replaces its asset, and
  # the placeholders where they were dropped
  defp cards(%{assigns: assigns} = socket) do
    held = Map.new(assigns.items, &{&1.dom_id, &1})

    rows =
      for %Changeset{} = row <-
            assigns.field.form.source |> SubformHelpers.current_entries(assigns.relation_key) |> List.wrap(),
          key = SubformHelpers.row_key(row) do
        dom_id = row |> SubformHelpers.row_name() |> dom_id()
        row_item(socket, row, {key, dom_id}, held[dom_id])
      end

    Enum.reduce(assigns.waiting, rows, &place_upload/2)
  end

  # A placeholder goes when its row has come
  defp place_upload(upload, cards) do
    case Enum.find_index(cards, &(&1.dom_id == upload.after)) do
      nil when is_nil(upload.after) -> [upload | cards]
      nil -> cards ++ [upload]
      index -> List.insert_at(cards, index + 1, upload)
    end
  end

  defp row_item(%{assigns: assigns}, row, {key, dom_id}, held) do
    entry = Changeset.apply_changes(row)

    assets =
      Map.new(assigns.asset_fields, fn field ->
        {field, row_asset(entry, field, assigns.media, held && held.assets[field])}
      end)

    replacing = assigns.replacing[SubformHelpers.row_name(row)]
    new_item(dom_id, Map.merge(entry, assets), key: key, row: row, assets: assets, replacing: replacing)
  end

  # The asset a row names in `field`: the latest copy seen, the preload when
  # that is the one named, or read
  defp row_asset(entry, field, media, held) do
    %{owner_key: key, related: related} = entry.__struct__.__schema__(:association, field)
    id = Map.get(entry, key)

    cond do
      is_nil(id) -> nil
      asset = media[{related, id}] -> asset
      match?(%{id: ^id}, Map.get(entry, field)) -> Map.get(entry, field)
      match?(%{id: ^id}, held) -> held
      true -> Brando.Repo.get(related, id)
    end
  end

  defp keep_media(socket, %schema{id: id} = asset), do: update(socket, :media, &Map.put(&1, {schema, id}, asset))

  @doc "A card's DOM id: the same from the row is added until it goes, also through its first save."
  def dom_id("id-" <> id), do: "transformer-item-#{id}"
  def dom_id(key), do: "transformer-item-#{key}"

  # Only the cards that changed are drawn again. The others keep what the
  # browser put on them: an open field with the focus in it, a drop highlight,
  # a drag in progress.
  defp redraw(%{assigns: %{initialized?: false}} = socket), do: socket

  defp redraw(%{assigns: %{items: before}} = socket) do
    rows = cards(%{socket | assigns: %{socket.assigns | waiting: []}})
    come = MapSet.new(rows, & &1.dom_id)
    uploads = Enum.reject(socket.assigns.waiting, &(&1.dom_id in come))
    items = Enum.reduce(uploads, rows, &place_upload/2)
    shown = MapSet.new(items, & &1.dom_id)

    socket
    |> assign(items: items, waiting: uploads)
    |> stop_replacing_gone(rows)
    |> update(:open_entries, &MapSet.intersection(&1, shown))
    |> update(:editing_dom_id, &if(&1 in shown, do: &1))
    |> update(:picking_dom_id, &if(&1 in shown, do: &1))
    |> draw(before, items)
    |> watch_processing()
  end

  # A listing that reads its neighbours (`listing_context`) is stale as soon as
  # any entry changes, and LiveView only re-renders a stream entry that is
  # inserted again — so put them all back.
  defp draw(%{assigns: %{subform: %{listing_context: true} = subform, relation_module: module}} = socket, before, items) do
    if Enum.map(before, &drawn(&1, module, subform)) == Enum.map(items, &drawn(&1, module, subform)),
      do: socket,
      else: stream(socket, :transformer_items, Enum.map(items, &stream_entry/1), reset: true)
  end

  defp draw(%{assigns: %{relation_module: module, subform: subform}} = socket, before, items) do
    held = Map.new(before, &{&1.dom_id, &1})
    order = Enum.map(items, & &1.dom_id)
    kept = Enum.filter(Map.keys(held), &(&1 in order))
    gone = Enum.reject(before, &(&1.dom_id in kept))
    before = Enum.map(before, & &1.dom_id)
    moved = MapSet.new(Registers.moves(before, order), &elem(&1, 0))

    socket = Enum.reduce(gone, socket, &stream_delete(&2, :transformer_items, stream_entry(&1)))

    items
    |> Enum.with_index()
    |> Enum.reduce(socket, fn {item, index}, socket ->
      entry = stream_entry(item)

      cond do
        item.dom_id in moved ->
          socket |> stream_delete(:transformer_items, entry) |> stream_insert(:transformer_items, entry, at: index)

        not is_map_key(held, item.dom_id) ->
          stream_insert(socket, :transformer_items, entry, at: index)

        drawn(held[item.dom_id], module, subform) != drawn(item, module, subform) ->
          stream_insert(socket, :transformer_items, entry)

        true ->
          socket
      end
    end)
  end

  # What a card draws. An input that didn't cast shows what was typed.
  defp drawn(%{row: row} = item, module, subform) do
    refused = for {column, _} <- row.errors, name <- [to_string(column), "_unused_#{column}"], do: name
    raw = Map.take(row.params || %{}, refused)

    galleries =
      for field <- Registers.galleries(module), do: row |> SubformHelpers.current_entries(field) |> Media.placements()

    picks =
      for %{name: field, type: type} when type in [:multi_select, :entries] <- subform.sub_fields,
          is_list(row.changes[field] || Map.get(row.data, field)),
          module.__schema__(:association, field),
          do: SubformHelpers.row_keys(row, field)

    {item.dom_id, Map.take(item.entry, drawn_fields(row, module)), row.errors, raw, item.assets, item.pending,
     item.replacing, galleries, picks}
  end

  # Not what a cast makes up for a new row, another time each time (a uid), nor
  # the numbers and stamps a save gives the rows
  defp drawn_fields(row, module) do
    params = Map.keys(row.params || %{})
    made_up = for {column, _} <- row.changes, to_string(column) not in params, do: column
    module.__schema__(:fields) -- [:sequence, :inserted_at, :updated_at | made_up]
  end

  defp watch_processing(%{assigns: %{items: items, image_field: image, video_field: video}} = socket) do
    socket
    |> ProcessingWatch.watch(__MODULE__, :image, for(item <- items, image, do: item.assets[image]))
    |> ProcessingWatch.watch(__MODULE__, :video, for(item <- items, video, do: item.assets[video]))
  end

  # What an editor did, on the form's rows by their keys
  defp edit_rows(socket, ops, typed \\ nil) do
    send_update(BrandoAdmin.Components.Form,
      id: socket.assigns.form_id,
      action: :edit_rows,
      field: socket.assigns.relation_key,
      ops: ops,
      typed: typed
    )

    socket
  end

  # `stream_configure`: without it the stream prefixes its DOM ids
  # ("transformer_items-<id>"), and every handler that looks an entry up by the
  # dom_id the markup sent back — toggle, remove, field edits, reorder —
  # silently matches nothing.
  #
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
                data-row-key={entry.item.key}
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
                    form_id={@form_id}
                    relation_key={@relation_key}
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
            <%!-- Outside its card, so an upload finds the row's key here --%>
            <div :if={@editing_item} data-row-key={@editing_item.key}>
              <.item_fields
                item={@editing_item}
                subform={@subform}
                image_field={@image_field}
                video_field={@video_field}
                relation_module={@relation_module}
                myself={@myself}
                form_id={@form_id}
                relation_key={@relation_key}
                current_user={@current_user}
              />
            </div>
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

    assigns =
      assigns
      |> assign(:image, assigns.image_field && item.assets[assigns.image_field])
      |> assign(:video, assigns.video_field && item.assets[assigns.video_field])
      |> assign(:entry, item.entry)
      |> assign(:pending, item.pending)
      |> assign(:replacing, item.replacing)
      |> assign(:listing_assigns, listing_assigns(item.entry, item.dom_id, assigns.myself, assigns.context))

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
  defp listing_context(%{subform: %{listing: listing, listing_context: true}, items: items})
       when not is_nil(listing) do
    ready = Enum.reject(items, & &1.pending)

    %{
      entries: Enum.map(ready, & &1.entry),
      index: ready |> Enum.with_index() |> Map.new(fn {item, index} -> {item.dom_id, index} end)
    }
  end

  defp listing_context(_assigns), do: nil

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
    form = Phoenix.HTML.FormData.to_form(item.row, as: "transformer_item", id: item.dom_id)

    # Asset fields get their own picker row rather than a regular input — the
    # standard image/video inputs bind to a changeset field path, and a
    # transformer item deliberately has none.
    skip_fields = [assigns.image_field, assigns.video_field] |> Enum.reject(&is_nil/1)

    assigns =
      assigns
      |> assign(:item_form, form)
      |> assign(:skip_fields, skip_fields)
      |> assign(:image_asset, assigns.image_field && item.assets[assigns.image_field])
      |> assign(:video_asset, assigns.video_field && item.assets[assigns.video_field])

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
      data-list={@subform.name}
      data-card={@item.key}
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
          form_id={input.type in [:gallery, :multi_select, :entries] && @form_id}
          row={{[@relation_key], @item.key}}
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

    case item && Map.get(item.entry, :title) do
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
    row = socket |> build_default(nil) |> SubformHelpers.new_row()
    {:noreply, edit_rows(socket, [{:insert, row, last_key(socket.assigns.items)}])}
  end

  # The client has sorted the batch by filename and validated it against the
  # configs advertised on the hook element. Placeholders go in immediately so
  # the whole drop is visible — and ordered — before a single byte lands.
  def handle_event("register_batch", %{"files" => files}, socket) when is_list(files) do
    last = List.last(socket.assigns.items)

    {uploads, _} =
      files
      |> Enum.map(&build_placeholder(&1, build_default(socket, nil)))
      |> Enum.reject(&is_nil/1)
      |> Enum.map_reduce(last && last.dom_id, &{%{&1 | after: &2}, &1.dom_id})

    {:noreply, socket |> update(:waiting, &(&1 ++ uploads)) |> redraw()}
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
         %{pending: nil} = item <- find_item(socket, dom_id) do
      name = SubformHelpers.row_name(item.row)
      state = Map.put(state, :shown, shown_assets(socket, item))
      {:noreply, socket |> drop_uploads([item]) |> update(:replacing, &Map.put(&1, name, state)) |> redraw()}
    else
      _ -> {:noreply, socket}
    end
  end

  # The upload is left to finish (or be cancelled from the upload manager);
  # when it lands, nothing is waiting for it, so the card keeps its asset and
  # the delivered file is appended as a new entry instead of being lost.
  def handle_event("cancel_replacement", %{"dom_id" => dom_id}, socket) do
    case find_item(socket, dom_id) do
      %{replacing: %{ref: ref}} = item ->
        {:noreply,
         socket
         |> abort_upload(ref)
         |> update(:cancelled_refs, &MapSet.put(&1, ref))
         |> stop_replacing(SubformHelpers.row_name(item.row))
         |> redraw()}

      _ ->
        {:noreply, socket}
    end
  end

  # --- Asset selection ---
  #
  # A card's inputs are not the main form's, so the regular asset inputs
  # cannot bind to them. The pickers can: they take an arbitrary event_target,
  # and the selection is written to the row exactly the way an upload is.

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

    case find_item(socket, dom_id) do
      nil -> {:noreply, socket}
      item -> {:noreply, put_item_asset(socket, item, field, nil)}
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
    case find_item(socket, dom_id) do
      nil ->
        {:noreply, socket}

      item ->
        socket = drop_uploads(socket, [item])
        {:noreply, if(item.pending, do: redraw(socket), else: edit_rows(socket, [{:remove, item.key}]))}
    end
  end

  def handle_event("sort_by_filename", _, socket) do
    field = socket.assigns.image_field
    path = fn item -> (field && item.assets[field] && Map.get(item.assets[field], :path)) || "" end
    {:noreply, socket.assigns.items |> Enum.sort_by(path) |> then(&reorder(socket, &1))}
  end

  # Each id names a card. One the client didn't name came since, and keeps its
  # place.
  def handle_event("sequenced_subform", %{"ids" => ids}, socket) do
    items = for id <- Enum.uniq(ids), item = find_item(socket, id), do: item
    {:noreply, reorder(socket, items)}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  # The hook serializes one field inside one row. Decode the regular form
  # names here so nested maps and repeated array controls keep their shape.
  def handle_event("update_field", %{"field" => field, "params" => params} = event, socket)
      when is_binary(params) do
    case Plug.Conn.Query.decode(params) do
      %{"transformer_item" => %{^field => value}} ->
        value = edited_languages(socket, field, value, event["edited"])
        handle_event("update_field", event |> Map.delete("params") |> Map.put("value", value), socket)

      _ ->
        {:noreply, socket}
    end
  end

  # Sent by the `Brando.TransformerFields` hook around an entry's inputs, and
  # by `set_field/4`. The form casts the raw value with the rest of the row.
  # Only the subform's own fields are accepted.
  def handle_event("update_field", %{"dom_id" => dom_id, "field" => field, "value" => value} = event, socket) do
    with %{name: name} <- editable_field(socket.assigns, field),
         %{pending: nil, key: key} <- find_item(socket, dom_id) do
      {:noreply, edit_rows(socket, [{:put, key, %{name => value}}], Map.take(event, ["push", "operation"]))}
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

        # The video exists now, but the transfer is what takes time, and can
        # fail: no row has it before the browser reports success.
        {:noreply,
         socket
         |> update_upload(request_ref, &%{&1 | status: :uploading})
         |> push_event("video_upload_url_ready", ProviderVideoUpload.ready_payload(result, user, filename, request_ref))}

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

  # Status updates arrive via PubSub when the webhook fires, so the placeholder
  # can retire here.
  def handle_event("video_upload_complete", params, socket) do
    ref = params["request_ref"]

    case ProviderVideoUpload.complete(ProviderVideoUpload.actor(socket), params) do
      {:ok, video} ->
        case deliver(socket, %{ref: ref, row_key: params["row_key"]}, socket.assigns.video_field, video) do
          {nil, socket} -> {:noreply, socket}
          {message, socket} -> {:reply, %{error: message}, socket}
        end

      failed ->
        message = ProviderVideoUpload.complete_error_message(failed)
        {:reply, %{error: message}, fail_pending_upload(socket, ref, message)}
    end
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

  # --- Items ---

  @doc """
  Builds an item, the single definition of its shape. Every construction site
  goes through here: hand-written literals drift, and a missing key surfaces
  as a KeyError from deep inside render rather than anywhere near the cause.

    * `entry` - the row's struct as the form has it, with its assets
    * `key` - the row's key, nil for a placeholder until its file has landed
    * `row` - the row's changeset, which its inputs draw. A placeholder's is the
      row it will add
    * `pending` - upload placeholder state, or nil for a row
    * `replacing` - upload state for a file dropped on an existing entry to
      replace its asset; the entry keeps its asset until it lands
    * `assets` - the assets of its fields, by field
    * `after` - the DOM id of the card a placeholder was dropped after

  Options: `:key`, `:row`, `:pending`, `:replacing` and `:assets`.
  """
  def new_item(dom_id, entry, opts \\ []) do
    %{
      dom_id: dom_id,
      entry: entry,
      key: Keyword.get(opts, :key),
      row: Keyword.get(opts, :row),
      pending: Keyword.get(opts, :pending),
      replacing: Keyword.get(opts, :replacing),
      assets: Keyword.get(opts, :assets, %{}),
      after: nil
    }
  end

  defp find_item(socket, dom_id), do: Enum.find(socket.assigns.items, &(&1.dom_id == dom_id))

  # The card of the row `key`, which can be its name too
  defp find_row(socket, key),
    do: Enum.find(socket.assigns.items, &(is_nil(&1.pending) && key in [&1.key, SubformHelpers.row_name(&1.row)]))

  # The key of the last row in `items`, nil when there is none. A placeholder
  # whose file has landed has its row, though the form hasn't drawn it yet.
  defp last_key(items), do: items |> Enum.reverse() |> Enum.find_value(& &1.key)

  # The order of the rows is the form's. A placeholder follows the card it was
  # put after.
  defp reorder(socket, items) do
    after_card = items |> Enum.map(& &1.dom_id) |> then(&Enum.zip(&1, [nil | &1])) |> Map.new()

    socket
    |> update(:waiting, fn uploads -> Enum.map(uploads, &%{&1 | after: Map.get(after_card, &1.dom_id, &1.after)}) end)
    |> redraw()
    |> edit_rows([{:reorder, for(%{key: key} when key != nil <- items, do: key)}])
  end

  # --- Placeholder helpers ---

  @doc """
  Builds a placeholder item for a dropped file, or `nil` when the file
  description cannot be tracked safely. `row` is the row the file adds.

  A placeholder is an ordinary item carrying a `pending` map. It renders as a
  queued card, and becomes a row of the form the moment its asset lands, on
  the card and in the place it was given on drop.
  """
  def build_placeholder(file, %Changeset{} = row) do
    if state = upload_state(file) do
      state.ref |> EntryRows.upload_key() |> dom_id() |> new_item(Changeset.apply_changes(row), row: row, pending: state)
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

  defp asset_field_for(socket, "image"), do: socket.assigns.image_field
  defp asset_field_for(socket, "video"), do: socket.assigns.video_field

  defp current_asset_id(socket, dom_id, field) do
    item = find_item(socket, dom_id)
    item && item.entry |> Map.get(:"#{field}_id")
  end

  # A picked asset lands on the item the same way an uploaded one does, so both
  # routes converge on one shape at save time.
  defp select_asset(socket, nil, _asset), do: socket

  defp select_asset(%{assigns: %{picking_dom_id: nil}} = socket, _field, _asset), do: socket

  defp select_asset(socket, field, asset) do
    dom_id = socket.assigns.picking_dom_id

    case find_item(socket, dom_id) do
      nil -> assign(socket, :picking_dom_id, nil)
      item -> socket |> put_item_asset(item, field, asset) |> assign(:picking_dom_id, nil)
    end
  end

  # What the editor chooses, or takes away, stands over a file still on its way
  # to the card.
  defp put_item_asset(socket, item, field, asset) do
    socket = if asset, do: keep_media(socket, asset), else: socket
    socket = if item.replacing, do: socket |> drop_uploads([item]) |> redraw(), else: socket
    edit_rows(socket, [{:put, item.key, %{"#{field}_id" => asset && asset.id}}])
  end

  # The ids of what a card shows
  defp shown_assets(_, nil), do: nil
  defp shown_assets(socket, item), do: for(field <- socket.assigns.asset_fields, do: Map.get(item.entry, :"#{field}_id"))

  # An entry holds an image or a video. Dropping one kind on an entry of the
  # other swaps it, rather than leaving both set.
  defp put_replacement(socket, key, ref, asset_field, asset) do
    others = for field <- socket.assigns.asset_fields, field != asset_field, into: %{}, do: {"#{field}_id", nil}
    edit_rows(socket, [{:deliver, key, ref, Map.put(others, "#{asset_field}_id", asset.id)}])
  end

  defp add_upload_row(socket, upload, asset_field, asset) do
    row = named_row(upload.row, upload.pending.ref, asset_field, asset)
    above = Enum.take_while(socket.assigns.items, &(&1.dom_id != upload.dom_id))
    landed = &if(&1.dom_id == upload.dom_id, do: %{&1 | key: SubformHelpers.row_key(row)}, else: &1)

    socket
    |> edit_rows([{:insert, row, last_key(above)}])
    |> update(:waiting, &Enum.map(&1, landed))
    |> redraw()
  end

  # A delivery with no placeholder to fill — an upload the batch never
  # registered, or one from before a remount. Add it rather than dropping the
  # asset on the floor.
  defp append_asset_row(socket, ref, asset_field, asset) do
    row = socket |> build_default(asset) |> named_row(ref, asset_field, asset)
    edit_rows(socket, [{:insert, row, last_key(socket.assigns.items)}])
  end

  # Named by the upload, the row is added once, however often it is delivered
  defp named_row(row, ref, asset_field, asset) do
    row = row |> Changeset.put_change(:"#{asset_field}_id", asset.id) |> SubformHelpers.new_row()
    if ref, do: %{row | params: Map.put(row.params, "_key", EntryRows.upload_key(ref))}, else: row
  end

  # Where an upload's ref is waited on: a placeholder of its own, or an existing
  # entry the file was dropped on to replace its asset.
  defp find_upload(_socket, nil), do: nil

  defp find_upload(%{assigns: %{waiting: uploads, replacing: replacing}}, ref) do
    replaced = for {name, %{ref: ^ref}} <- replacing, do: {:replacing, name}
    Enum.find_value(uploads, List.first(replaced), &(&1.pending.ref == ref && {:pending, &1}))
  end

  defp stop_replacing(socket, name), do: update(socket, :replacing, &Map.delete(&1, name))

  # A row someone else removed takes its upload along
  defp stop_replacing_gone(%{assigns: %{replacing: replacing}} = socket, _) when replacing == %{}, do: socket

  defp stop_replacing_gone(%{assigns: %{replacing: replacing}} = socket, rows) do
    gone = Map.drop(replacing, Enum.map(rows, &SubformHelpers.row_name(&1.row)))
    drop_refs(socket, for({_, %{ref: ref}} <- gone, do: ref))
  end

  defp update_upload(socket, ref, fun) do
    case find_upload(socket, ref) do
      {:pending, _} ->
        socket |> update(:waiting, &update_waiting(&1, ref, fun)) |> redraw()

      {:replacing, name} ->
        socket |> update(:replacing, &Map.update!(&1, name, fun)) |> redraw()

      nil ->
        socket
    end
  end

  defp update_waiting(uploads, ref, fun) do
    for upload <- uploads,
        do: if(upload.pending.ref == ref, do: %{upload | pending: fun.(upload.pending)}, else: upload)
  end

  defp progress_pending_upload(socket, ref, percentage),
    do: update_upload(socket, ref, &%{&1 | status: :uploading, progress: clamp(percentage)})

  # A failed replacement leaves the entry as it was, so the failure is a toast
  # rather than a failed card.
  defp fail_pending_upload(socket, ref, message) do
    case find_upload(socket, ref) do
      {:pending, _} -> update_upload(socket, ref, &%{&1 | status: :error, error: message})
      {:replacing, name} -> socket |> stop_replacing(name) |> redraw() |> alert_upload_failure(message)
      nil -> alert_upload_failure(socket, message)
    end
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

  defp abort_upload(socket, ref), do: push_event(socket, "transformer:abort_upload", %{ref: ref})

  # Cards that stop waiting for their upload: removed, given a second file, or
  # replaced by a restored copy. The upload stops, and if it lands anyway, it
  # adds no row. That is kept in the entry's document, so it holds after a
  # remount too.
  defp drop_uploads(socket, items),
    do: drop_refs(socket, for(item <- items, %{ref: ref} <- [item.pending, item.replacing], do: ref))

  defp drop_refs(socket, []), do: socket

  defp drop_refs(socket, refs) do
    refs
    |> Enum.reduce(socket, &abort_upload(&2, &1))
    |> update(:waiting, &Enum.reject(&1, fn item -> item.pending.ref in refs end))
    |> update(:replacing, &Map.reject(&1, fn {_, %{ref: ref}} -> ref in refs end))
    |> edit_rows(Enum.map(refs, &{:drop_upload, &1}))
  end

  # The field an `update_field` may change: one of the subform's inputs, and
  # not an asset (those have their own picker).
  defp editable_field(assigns, field) do
    skip = [assigns.image_field, assigns.video_field]

    Enum.find(assigns.subform.sub_fields, fn input ->
      to_string(input.name) == field and input.name not in skip and input.type not in [:image, :video]
    end)
  end

  # A field in several languages is sent with all of them. Those that nobody
  # typed in (`names` are the inputs someone did) can be a colleague's by now.
  defp edited_languages(%{assigns: assigns}, field, %{} = values, [_ | _] = names) do
    with %{name: name} <- editable_field(assigns, field),
         Brando.Type.I18nString <- Registers.type(assigns.relation_module, name) do
      Map.take(values, for(input <- names, is_binary(input), language <- input_language(input, field), do: language))
    else
      _ -> values
    end
  end

  defp edited_languages(_, _, value, _), do: value

  defp input_language(input, field) do
    case Plug.Conn.Query.decode(input) do
      %{"transformer_item" => %{^field => %{} = languages}} -> Map.keys(languages)
      _ -> []
    end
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

  # The new row an upload of `asset`, or the Add button, starts with
  defp build_default(%{assigns: assigns}, asset) do
    entry = Changeset.apply_changes(assigns.field.form.source)
    values = build_default(assigns.subform, assigns.relation_module, entry, asset)
    assigns.relation_module |> struct() |> Changeset.change(values) |> Map.put(:action, :insert)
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

  # A Blueprint `default` may have string keys, as params do. A changeset
  # takes none, so they become the schema's field names; an atom key wins.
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
