defmodule BrandoAdmin.Components.Form.WorkingCopy do
  @moduledoc """
  The page of a working copy: an older revision of an entry, opened to be changed and
  saved over the entry, or stored as a revision of its own.

  A form shows one document for as long as it lives, and the address says which: the
  entry, or with `?revision=12&copy=<uuid>` after it a working copy of revision 12. The
  way from one to the other is a navigation. The one exception is a save: the copy is
  the entry then, so its page becomes the entry's in place, as a new entry's does.

  The ID is the copy's own (`Brando.Drafts.RecoveryDraft`, `copy_id`). It is the same
  after a reload, in another tab and on another day, until the copy is saved or a
  revision is activated from it. Whoever else opens the address gets a copy of their
  own of that revision.

  The form LiveView reads the address when it mounts, and leaves what it names in the
  process for the form (`found/2`), as `BrandoAdmin.LiveView.Form.Tabs` does the tab's state.
  """

  use Phoenix.Component
  use Gettext, backend: Brando.Gettext

  import Phoenix.LiveView, only: [attach_hook: 4, push_navigate: 2, push_patch: 2]

  alias Brando.Drafts
  alias Brando.EditSession
  alias Brando.Revisions
  alias Brando.Tenant.Topic
  alias BrandoAdmin.Components.Form.SharedText
  alias BrandoAdmin.LiveView.Form.Tabs
  alias Phoenix.PubSub

  @found {__MODULE__, :found}
  @uri {__MODULE__, :uri}

  @type t :: %{id: Ecto.UUID.t(), revision: non_neg_integer()}

  @typedoc """
  What the address names: the `copy` with the `revision` it is of, whose colours that
  would refuse a save are `cleared`, and its open `drafts`. Or that it is `over`, by ID.
  """
  @type found :: %{
          optional(:copy) => t(),
          optional(:place) => String.t(),
          optional(:revision) => struct() | nil,
          optional(:cleared) => list(),
          optional(:drafts) => [struct()],
          optional(:over) => Ecto.UUID.t()
        }

  @doc """
  The page of `entry_id` shows what the address in `params` names. It is the entry's
  when that is nothing there is any more, and its user is told.
  """
  def mount(socket, schema, entry_id, params) do
    copy = read(params)
    user = socket.assigns[:current_user]
    open? = copy != nil and user != nil and schema.has_trait(Brando.Trait.Revisioned)
    Process.put(@found, {schema, to_string(entry_id), if(open?, do: find(schema, entry_id, user, copy), else: %{})})
    attach_hook(socket, :b_form_document, :handle_params, &handle_params/3)
  end

  defp find(schema, entry_id, user, %{id: id, revision: number} = copy) do
    {:ok, entry_id} = Ecto.Type.cast(schema.__schema__(:type, :id), entry_id)
    identity = Drafts.identity(schema, entry_id, user.id)

    if Drafts.copy_ended?(identity, id) do
      tell(user, over_message())
      %{over: id}
    else
      found = Revisions.get_revision(schema, entry_id, number)

      # A colour stored before values were checked would refuse the save: it comes back
      # empty, as when the revision is activated
      {revision, cleared} =
        case found do
          {:ok, {_revision, {_number, revision}}} -> Brando.Color.clear_invalid(revision)
          _ -> {nil, []}
        end

      drafts = Drafts.of_copy(identity, id)

      cond do
        # The entry offers it to look at
        Enum.any?(drafts, &({:ok, &1.content_id} != content())) ->
          tell(user, gettext("This environment's content has been replaced"))
          %{}

        revision || drafts != [] ->
          place = EditSession.copy_name(entry_id, user.id, id)
          %{copy: copy, place: place, revision: revision, cleared: cleared, drafts: drafts}

        true ->
          tell(user, unreadable(found))
          %{}
      end
    end
  end

  # In a schema that no environment has the content is without a name
  defp content, do: with(:error <- SharedText.content(), do: {:ok, nil})

  defp tell(user, message), do: BrandoAdmin.Toast.send_to(user, message, %{level: :info, type: :notification})

  defp unreadable({:error, {:revision, reason}}), do: Revisions.unreadable_message(reason)
  defp unreadable(_not_found), do: gettext("This revision no longer exists.")

  defp read(%{"revision" => revision, "copy" => copy}) when is_binary(revision) do
    with {:ok, id} <- Ecto.UUID.cast(copy), {revision, ""} when revision >= 0 <- Integer.parse(revision) do
      %{id: id, revision: revision}
    else
      _ -> nil
    end
  end

  defp read(_params), do: nil

  @doc "What the editor of a copy that is over is told, where it was shown."
  def over_message,
    do: gettext("This working copy has been saved, or a revision was activated from it. You see the entry as it is now.")

  attr :id, :string, required: true
  attr :copy, :map, required: true, doc: "with the fields it is from before, in words (`:older_than`)"
  attr :published?, :boolean, default: false, doc: "whether the entry it goes into is"

  @doc """
  Says above the form which revision it shows and where a save of it goes, with the way
  back to the entry.
  """
  def notice(assigns) do
    ~H"""
    <div :if={@copy} id={@id} class="tab-notice tab-notice--banner" role="status" data-testid="working-copy-notice">
      <p class="tab-notice-text">
        <Brando.HTML.Icon.icon name="rotate-ccw-clock" class="tab-notice-icon" />
        <span>
          {gettext("Revision %{revision} is open as a working copy.", revision: @copy.revision)}
          {if @published?,
            do: gettext("When you save, it goes into the published entry."),
            else: gettext("When you save, it goes into the entry.")}
          <span :if={@copy[:older_than]}>
            {gettext("It is from before these fields, which keep what the entry has now: %{fields}.",
              fields: @copy.older_than
            )}
          </span>
        </span>
      </p>
      <.link navigate={path()} class="btn">{gettext("Back to the entry")}</.link>
    </div>
    """
  end

  @doc "What a button that saves says, which in a copy puts it into the entry."
  @spec save_label(t() | nil, :close | :stay | :new) :: String.t()
  def save_label(nil, :close), do: gettext("Save and close")
  def save_label(nil, :stay), do: gettext("Save and continue editing")
  def save_label(nil, :new), do: gettext("Save and create new")
  def save_label(_copy, :close), do: gettext("Save to the entry and close")
  def save_label(_copy, :stay), do: gettext("Save to the entry and continue editing")
  def save_label(_copy, :new), do: gettext("Save to the entry and create new")

  @doc "What the address of this page names of the entry, for its form: nothing when that is the entry."
  @spec found(module(), term()) :: found()
  def found(schema, entry_id) do
    entry = {schema, to_string(entry_id)}

    case Process.get(@found) do
      {schema, id, found} when {schema, id} == entry -> found
      _ -> %{}
    end
  end

  @doc """
  Where the page of an entry is, in all that it tells others of itself and hears of them: who
  is there, the field and the block they are in, and what only they have. That is the entry,
  or the copy the page shows, which is its editor's own.
  """
  @spec place(module(), term()) :: term()
  def place(schema, entry_id), do: found(schema, entry_id)[:place] || entry_id

  @doc "The topic for `event` where the page of the entry is."
  @spec topic(String.t(), module(), term()) :: String.t()
  def topic(event, schema, entry_id), do: Topic.entry(event, schema, place(schema, entry_id))

  @doc "Hears of the others where the page of the entry is."
  def listen(schema, entry_id) do
    for event <- ~w(dirty_fields active_field block_presence),
        do: PubSub.subscribe(Brando.pubsub(), topic(event, schema, entry_id))

    :ok
  end

  @doc "The working copy the page shows is saved, and is the entry from here on."
  def saved, do: Process.delete(@found)

  @doc "The address this page is on, with `copy`, or as the entry's own."
  @spec path(t() | nil) :: String.t()
  def path(copy \\ nil) do
    uri = URI.parse(Process.get(@uri) || "")
    kept = for {name, value} <- URI.query_decoder(uri.query || ""), name not in ~w(revision copy), do: {name, value}
    query = kept ++ if(copy, do: [{"revision", copy.revision}, {"copy", copy.id}], else: [])
    if query == [], do: uri.path, else: uri.path <> "?" <> URI.encode_query(query)
  end

  # An address that names a copy this process doesn't show: it is over, or there is no
  # such thing. One that names another than it shows is another page's.
  defp handle_params(params, uri, socket) do
    Process.put(@uri, uri)
    shown = with {_schema, _entry_id, found} <- Process.get(@found), do: found[:copy]

    case {read(params), shown} do
      {copy, copy} -> {:cont, follow_tabs(socket, copy)}
      {_named, nil} -> {:cont, push_patch(socket, to: path(), replace: true)}
      {named, _shown} -> {:halt, push_navigate(socket, to: path(named), replace: true)}
    end
  end

  # A copy that is saved is the entry: its tab edits that from here on, and is there with the
  # others, who are told where in it, as somebody who comes is
  defp follow_tabs(%{assigns: %{tab_access: %{copy: tab} = access}} = socket, nil) when tab != nil do
    listen(access.schema, access.entry_id)
    for part <- [:fields, :blocks], do: send(self(), {:editor_joined, %{tab: nil, part: part}})
    Tabs.move(socket)
  end

  defp follow_tabs(socket, _copy), do: socket
end
