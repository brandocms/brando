defmodule BrandoAdmin.AI.AssistantLive do
  @moduledoc """
  The content assistant workspace: a conversation beside the proposal it
  prepares.

  The model only reads content and prepares proposals (see `Brando.AI.Agent`).
  This view shows the proposal under review — built from the stored, frozen
  operations — and is the only place a proposal is approved and applied: one
  explicit click approves exactly the version on screen and applies it.

  Proposals from tools connected over MCP have no conversation. They are
  listed under "From connected tools" (`/admin/assistant/connected`), where
  the list takes the conversation's place beside the same review.
  """
  use BrandoAdmin, :live_view
  use BrandoAdmin.Toast
  use Gettext, backend: Brando.Gettext

  import Ecto.Query, only: [from: 2]
  require Logger

  alias Brando.AI.Agent
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.ImageReplacement
  alias Brando.Content.Proposals.Review
  alias Brando.MCP
  alias Brando.MCP.Watch
  alias Brando.Repo
  alias BrandoAdmin.Components.ImagePicker
  alias BrandoAdmin.Components.ToolSteps
  alias BrandoAdmin.Components.VideoPicker
  alias BrandoAdmin.Images.Sources
  alias Phoenix.LiveView.JS

  def __authorization__, do: {:use, :assistant}

  def mount(_params, %{"user_token" => token}, socket) do
    socket = BrandoAdmin.Hooks.assign_current_user(socket, token)
    Gettext.put_locale(Brando.Gettext, to_string(socket.assigns.current_user.language))
    deliver_topic = "form:" <> Ecto.UUID.generate()
    if connected?(socket), do: Phoenix.PubSub.subscribe(Brando.pubsub(), deliver_topic)
    if connected?(socket), do: Proposals.subscribe(socket.assigns.current_user)

    {:ok,
     socket
     |> assign(
       socket_connected: connected?(socket),
       deliver_topic: deliver_topic,
       available?: Agent.available?(),
       ai_installed?: Brando.AI.available?(),
       video_uploads?: Brando.default_video_upload_strategy() == :local,
       scope_label: scope_label(socket),
       conversation: nil,
       target: nil,
       guidance: [],
       configurable?: Agent.Guidance.configurable?(socket.assigns.current_user),
       conversations: [],
       messages: [],
       turns: [],
       cost: nil,
       shared: nil,
       publish: MapSet.new(),
       review_link: nil,
       share_choice: nil,
       share_url: nil,
       run: nil,
       progress: nil,
       proposal: nil,
       unloadable_id: nil,
       review: [],
       replacements: [],
       media: %{},
       receipt: nil,
       error: nil,
       draft: "",
       show_history: false,
       applying: false,
       preview: nil,
       preview_keys: [],
       proposal_id: nil,
       connected: [],
       connected_count: 0,
       connections: %{},
       connected_states: %{},
       expiry_timer: nil,
       stale: nil
     )}
  end

  # A proposal a colleague shared for review: read-only, with page previews.
  def handle_params(%{"token" => token} = params, _uri, socket) do
    if match?(%{token: ^token}, socket.assigns.shared) and preview_patch?(socket, params),
      do: {:noreply, preview_param(socket, params)},
      else: shared_review(socket, token, params)
  end

  def handle_params(%{"conversation_id" => id}, _uri, socket) do
    user = socket.assigns.current_user

    case Agent.get_conversation(id, user) do
      {:ok, conversation} ->
        if (connected?(socket) and socket.assigns.conversation) && socket.assigns.conversation.id != id,
          do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic(socket.assigns.conversation.id))

        if connected?(socket), do: Agent.subscribe(conversation.id)
        run = Agent.latest_run(id, user)
        same? = match?(%{id: ^id}, socket.assigns.conversation)

        {:noreply,
         socket
         |> then(&if(same?, do: &1, else: leave_review(&1)))
         # A run still working after a reconnect or a restart can be stopped.
         |> assign(conversation: conversation, error: nil, receipt: nil, progress: nil)
         |> assign_run(run)
         |> assign_conversations()
         |> assign_messages()
         # Read after the messages: a run working meanwhile points the
         # conversation at its proposal before it writes the tool result.
         |> assign(:conversation, reload(conversation, user))
         |> assign_proposal()
         |> assign_guidance()
         |> assign_connected()}

      {:error, message} ->
        {:noreply, socket |> put_toast(:error, message) |> push_patch(to: "/admin/assistant")}
    end
  end

  # Proposals from tools connected over MCP: the list, and the one chosen.
  def handle_params(params, _uri, %{assigns: %{live_action: :connected}} = socket) do
    id = uuid(params["proposal_id"])

    if match?(%{id: ^id}, socket.assigns.proposal) and preview_patch?(socket, params),
      do: {:noreply, preview_param(socket, params)},
      else: connected_review(socket, id, params)
  end

  # `?content_type=…&id=…&field=…` comes from the block editor's Build with
  # AI action: the conversation started here works on that entry.
  def handle_params(params, _uri, socket) do
    {target, socket} =
      case params do
        %{"content_type" => _, "id" => _} ->
          case Agent.target(params, socket.assigns.current_user) do
            {:ok, target} -> {target, socket}
            {:error, message} -> {nil, put_toast(socket, :error, message)}
          end

        _ ->
          {nil, socket}
      end

    {:noreply,
     socket
     |> leave_review()
     |> assign(
       conversation: nil,
       messages: [],
       turns: [],
       cost: nil,
       run: nil,
       proposal: nil,
       unloadable_id: nil,
       review: [],
       replacements: [],
       receipt: nil,
       error: nil
     )
     |> assign(:target, target)
     |> put_prompt(params)
     |> assign_conversations()
     |> assign_guidance()
     |> assign_connected()}
  end

  # `?prompt=…` comes from the command palette's "Ask the Assistant about…":
  # the question waits in the composer, to be sent or changed.
  defp put_prompt(socket, %{"prompt" => prompt}) when is_binary(prompt) and prompt != "",
    do: assign(socket, :draft, String.slice(prompt, 0, 2000))

  defp put_prompt(socket, _params), do: socket

  ## Render

  def render(%{shared: %{}} = assigns) do
    ~H"""
    <div class="assistant-workspace is-shared" id="assistant">
      <header class="assistant-header">
        <div class="assistant-heading">
          <span class="assistant-mark" aria-hidden="true"><.icon name="eye" /></span>
          <div>
            <h1>{gettext("Proposal for review")}</h1>
            <p>
              {gettext("Shared by %{name}. You can look at the changes and the pages; only %{name} can apply them.",
                name: @shared.by || gettext("a colleague")
              )}
            </p>
          </div>
        </div>
      </header>
      <section class="assistant-review is-shared" aria-label={gettext("Proposal")}>
        <.review
          proposal={@proposal}
          review={@review}
          replacements={@replacements}
          media={@media}
          aliases={%{}}
          receipt={nil}
          origin={origin_label(@proposal)}
          run={nil}
          error={@error}
          applying={false}
          preview={@preview}
          shared
          share_url={@share_url}
        />
      </section>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="assistant-workspace" id="assistant">
      <header class="assistant-header">
        <div class="assistant-heading">
          <span class="assistant-mark" aria-hidden="true"><.icon name="sparkles" /></span>
          <div>
            <h1>{gettext("Assistant")}</h1>
            <p>{gettext("Create and edit content across entries. Nothing changes until you apply it.")}</p>
          </div>
        </div>
        <div class="assistant-header-actions">
          <span class="assistant-scope">
            <.icon name="globe" />{@scope_label}<span aria-hidden="true">·</span>{language_label(
              @conversation || (@target && @target["language"])
            )}
          </span>
          <div class="assistant-history">
            <button
              type="button"
              class="btn btn--quiet"
              phx-click="toggle_history"
              aria-expanded={to_string(@show_history)}
              aria-controls="assistant-history-list"
            >
              <.icon name="clock" />{gettext("Recent conversations")}
            </button>
            <ul :if={@show_history} id="assistant-history-list" class="assistant-history-list">
              <li :if={@conversations == []} class="assistant-history-empty">{gettext("No conversations yet")}</li>
              <li :for={conversation <- @conversations}>
                <.link
                  patch={"/admin/assistant/#{conversation.id}"}
                  aria-current={@conversation && @conversation.id == conversation.id && "page"}
                >
                  <span>{conversation.title || gettext("Untitled")}</span>
                  <BrandoAdmin.Dates.time at={conversation.updated_at} />
                </.link>
              </li>
            </ul>
          </div>
          <.link patch="/admin/assistant" class="btn">
            <.icon name="plus" />{gettext("New conversation")}
          </.link>
        </div>
      </header>

      <details
        :if={@live_action != :connected and (@guidance != [] or @configurable?)}
        class="assistant-guidance"
        id="assistant-guidance"
      >
        <summary>
          <.icon name="book-open" />
          <span :if={@guidance != []}>{gettext("Site guidance in use")}</span>
          <span :if={@guidance == []}>{gettext("No site guidance")}</span>
        </summary>
        <div class="assistant-guidance-body">
          <p>
            {gettext(
              "The assistant follows this guidance for the site. Your own requests take precedence, and every proposal is still reviewed."
            )}
          </p>
          <div :for={part <- @guidance} class="assistant-guidance-part">
            <h3>
              {if part.source == :admin, do: gettext("From the administrators"), else: gettext("From the site's code")}
            </h3>
            <pre>{part.text}</pre>
          </div>
          <.link :if={@configurable?} navigate="/admin/config/assistant" class="assistant-link-button">
            {gettext("Edit guidance")}
          </.link>
        </div>
      </details>

      <div :if={!@available? and @live_action != :connected} class="assistant-notice" role="status">
        <%= if @ai_installed? do %>
          {gettext(
            "No AI model is configured for this site. Add a model and key to the Brando.AI configuration to use the assistant."
          )}
        <% else %>
          {gettext("AI is not installed on this site. Add the req_llm dependency to the site's mix.exs to use the assistant.")}
        <% end %>
      </div>

      <div class="assistant-body">
        <.connected
          :if={@live_action == :connected}
          proposals={@connected}
          states={@connected_states}
          connections={@connections}
          proposal_id={@proposal_id}
        />
        <section :if={@live_action != :connected} class="assistant-chat" aria-label={gettext("Conversation")}>
          <div class="assistant-chat-title">
            <div>
              <h2>{(@conversation && @conversation.title) || gettext("New conversation")}</h2>
              <span :if={@conversation}><BrandoAdmin.Dates.time at={@conversation.inserted_at} format={:long} /></span>
            </div>
            <.link
              :if={@connected_count > 0 or @connected != []}
              patch="/admin/assistant/connected"
              class="btn btn--quiet assistant-connected-link"
            >
              <.icon name="plug" />{gettext("From connected tools")}
              <span :if={@connected_count > 0} class="assistant-count">
                {@connected_count}<span class="visually-hidden">{gettext("waiting for review")}</span>
              </span>
            </.link>
          </div>

          <.destination target={(@conversation && @conversation.target) || @target} />

          <div
            class="assistant-messages"
            id="assistant-messages"
            phx-hook="Brando.AssistantMessages"
            data-conversation={@conversation && @conversation.id}
            tabindex="0"
            aria-live="polite"
          >
            <div class="assistant-messages-inner">
              <p :if={@messages == []} class="assistant-intro">
                {gettext(
                  "Describe the changes you want: which entries, which media and where it goes. Attach media first and refer to it as image1, video1 and so on."
                )}
              </p>
              <.message
                :for={item <- @turns}
                item={item}
                media={@media}
                aliases={aliases(@conversation)}
                available?={@available? and !running?(@run)}
              />
              <div :if={@progress} id="assistant-progress" class="assistant-progress" role="status">
                <span class="assistant-spinner" aria-hidden="true"></span>
                <span>{@progress}</span>
                <button :if={!stopping?(@run)} type="button" class="assistant-link-button" phx-click="cancel_run">
                  {gettext("Stop")}
                </button>
              </div>
            </div>
          </div>

          <.attachments conversation={@conversation} media={@media} used={used_aliases(@proposal)} />

          <form id="assistant-composer" class="assistant-composer" phx-submit="send" phx-change="draft">
            <label for="assistant-input" class="visually-hidden">{gettext("Message")}</label>
            <textarea
              id="assistant-input"
              name="message"
              rows="3"
              phx-hook="Brando.AssistantComposer"
              placeholder={
                if @proposal,
                  do: gettext("Ask for an adjustment…"),
                  else: gettext("Describe the content changes…")
              }
              disabled={!@available?}
            >{@draft}</textarea>
            <div class="assistant-composer-actions">
              <div
                id="assistant-upload"
                phx-hook="Brando.UploadTrigger"
                data-kind="ai_conversation"
                data-component-id="assistant"
                data-asset-type="image"
                data-allowed-types={if @video_uploads?, do: "image,video", else: "image"}
                data-deliver-topic={@deliver_topic}
                data-config-target="default"
                data-click-mode="trigger"
                class="assistant-upload"
              >
                <button
                  type="button"
                  class="assistant-tool upload-trigger"
                  disabled={!@available?}
                  data-tooltip={gettext("Upload images or videos")}
                >
                  <.icon name="upload" /><span class="visually-hidden">{gettext("Upload")}</span>
                </button>
                <input
                  type="file"
                  class="file-input"
                  multiple
                  accept={if @video_uploads?, do: "image/*,video/*", else: "image/*"}
                  aria-label={gettext("Upload media")}
                />
              </div>
              <button
                type="button"
                class="assistant-tool"
                phx-click={JS.push("browse_library", value: %{kind: "image"}) |> toggle_drawer("#image-picker")}
                disabled={!@available?}
                data-tooltip={gettext("Attach images from the media library")}
              >
                <.icon name="image" /><span class="visually-hidden">{gettext("Images")}</span>
              </button>
              <button
                type="button"
                class="assistant-tool"
                phx-click={JS.push("browse_library", value: %{kind: "video"}) |> toggle_drawer("#video-picker")}
                disabled={!@available?}
                data-tooltip={gettext("Attach videos from the media library")}
              >
                <.icon name="film" /><span class="visually-hidden">{gettext("Videos")}</span>
              </button>
              <span :if={attached_count(@conversation) > 0} class="assistant-attached-count">
                {ngettext("%{count} attached", "%{count} attached", attached_count(@conversation))}
              </span>
              <button
                type="submit"
                class="assistant-send"
                disabled={!@available? or running?(@run)}
                aria-label={gettext("Send")}
              >
                <.icon name="arrow-up" />
              </button>
            </div>
          </form>
          <p class="assistant-footnote">
            {gettext("Changes are only applied after your confirmation.")}
            <span :if={@cost && @cost > 0} class="assistant-cost" title={gettext("Estimated from the model's token prices")}>
              {gettext("Estimated cost so far: %{cost}", cost: format_cost(@cost))}
            </span>
          </p>
        </section>

        <section class="assistant-review" aria-label={gettext("Proposal")}>
          <.review
            proposal={@proposal}
            review={@review}
            replacements={@replacements}
            media={@media}
            aliases={aliases(@conversation)}
            receipt={@receipt}
            run={@run}
            error={@error}
            applying={@applying}
            preview={@preview}
            publish={@publish}
            review_link={@review_link}
            share_choice={@share_choice}
            share_url={@share_url}
            origin={origin_label(@proposal)}
            connected={@live_action == :connected}
            connected_empty?={@connected == []}
            unloadable_id={@unloadable_id}
            stale={@stale}
          />
        </section>
      </div>

      <.live_component module={ImagePicker} id="image-picker" current_user={@current_user} />
      <.live_component module={VideoPicker} id="video-picker" current_user={@current_user} />
    </div>
    """
  end

  attr :proposals, :list, required: true
  attr :proposal_id, :string, default: nil
  attr :connections, :map, default: %{}
  attr :states, :map, default: %{}, doc: "each proposal's state by id, as `connected_state/1` read it"

  # Where the conversation is otherwise: the proposals connected tools made.
  defp connected(assigns) do
    ~H"""
    <section class="assistant-chat assistant-connected" aria-labelledby="assistant-connected-title">
      <div class="assistant-chat-title">
        <div>
          <h2 id="assistant-connected-title">{gettext("From connected tools")}</h2>
        </div>
      </div>
      <p class="assistant-intro">
        {gettext(
          "Proposals that tools such as Claude Code prepared as you, through MCP. Review and apply them here. To change one, ask the tool again."
        )}
      </p>
      <p :if={@proposals == []} class="assistant-connected-empty">
        {gettext("No proposals from connected tools.")}
      </p>
      <ul :if={@proposals != []} class="assistant-connected-list" id="assistant-connected-list">
        <li :for={record <- @proposals}>
          <.link
            patch={"/admin/assistant/connected/#{record.id}"}
            aria-current={@proposal_id == record.id && "page"}
            data-proposal-id={record.id}
          >
            <span class="assistant-connected-summary">{record.summary || gettext("Untitled proposal")}</span>
            <span class="assistant-connected-meta">
              <span>{origin_label(record)}</span>
              <BrandoAdmin.Dates.time at={record.inserted_at} />
            </span>
            <span
              class={["badge", connected_state_tone(@states[record.id])]}
              data-testid={"assistant-state-#{@states[record.id]}"}
            >
              {connected_state_label(@states[record.id])}
            </span>
          </.link>
          <.link
            :if={@connections[record.client]}
            navigate={@connections[record.client]}
            class="assistant-connected-live"
            data-testid="assistant-connected-live"
          >
            {gettext("Follow live")}
          </.link>
        </li>
      </ul>
    </section>
    """
  end

  attr :item, :map, required: true
  attr :media, :map, default: %{}
  attr :aliases, :map, default: %{}
  attr :available?, :boolean, default: false

  defp message(%{item: %{role: "request"}} = assigns) do
    ~H"""
    <section class={["assistant-request", @item.open? && "is-open"]} aria-label={gettext("The assistant asks for media")}>
      <header>
        <.icon name={if @item.kind == "video", do: "film", else: "image"} />
        <span>
          {if @item.kind == "video",
            do: gettext("The assistant asks for videos"),
            else: gettext("The assistant asks for images")}
        </span>
      </header>
      <p :if={@item.reason} class="assistant-request-reason">{@item.reason}</p>
      <div :if={@item.open? and @item.suggested != []} class="assistant-request-suggestions">
        <button
          :for={id <- @item.suggested}
          type="button"
          class={["assistant-request-item", Map.has_key?(@aliases, {to_kind(@item.kind), id}) && "is-picked"]}
          phx-click={"select_#{@item.kind}"}
          phx-value-id={id}
          aria-pressed={to_string(Map.has_key?(@aliases, {to_kind(@item.kind), id}))}
          title={media_label(%{kind: @item.kind, id: id}, @aliases, @media)}
          disabled={!@available?}
        >
          <.thumb media={@media} kind={@item.kind} id={id} />
          <span :if={Map.has_key?(@aliases, {to_kind(@item.kind), id})} class="assistant-request-alias">
            {@aliases[{to_kind(@item.kind), id}]["alias"]}
          </span>
        </button>
      </div>
      <button
        :if={@item.open?}
        type="button"
        class="btn btn--ai assistant-request-use"
        phx-click="send"
        phx-value-message={gettext("I have attached the media. Use it.")}
        disabled={!@available? or attached(@aliases, @item.kind) == 0}
      >
        {if attached(@aliases, @item.kind) == 0,
          do: gettext("Pick some above, or choose another way"),
          else: ngettext("Use the %{count} I attached", "Use the %{count} I attached", attached(@aliases, @item.kind))}
        <.icon :if={attached(@aliases, @item.kind) > 0} name="arrow-right" />
      </button>
      <div :if={@item.open?} class="assistant-request-other">
        <span>{gettext("Or")}</span>
        <button
          type="button"
          phx-click={JS.push("browse_library", value: %{kind: @item.kind}) |> toggle_drawer("##{@item.kind}-picker")}
          disabled={!@available?}
        >
          <.icon name="layers" />{gettext("Browse the library")}
        </button>
        <button
          type="button"
          phx-click={JS.dispatch("click", to: "#assistant-upload .upload-trigger")}
          disabled={!@available?}
        >
          <.icon name="upload" />{gettext("Upload")}
        </button>
        <button
          type="button"
          class="is-ai"
          phx-click="send"
          phx-value-message={gettext("Choose suitable ones from the library yourself.")}
          disabled={!@available?}
        >
          <.icon name="sparkles" />{gettext("Let the assistant choose")}
        </button>
      </div>
    </section>
    """
  end

  defp message(%{item: %{role: "user"}} = assigns) do
    ~H"""
    <div id={"assistant-message-#{@item.id}"} class="assistant-message is-user">
      <span class="assistant-author">{gettext("You")}</span>
      <div class="assistant-bubble">{@item.content}</div>
    </div>
    """
  end

  defp message(%{item: %{role: "steps"}} = assigns) do
    ~H"""
    <ul id={"assistant-steps-#{hd(@item.steps).id}"} class="assistant-steps">
      <li :for={step <- @item.steps} id={"assistant-step-#{step.id}"} data-assistant-step>
        <.icon name="check" />
        <span class="assistant-step-label"><ToolSteps.text parts={step.parts} /></span>
      </li>
    </ul>
    """
  end

  defp message(assigns) do
    ~H"""
    <div id={"assistant-message-#{@item.id}"} class="assistant-message is-assistant">
      <span class="assistant-author"><.icon name="sparkles" />{gettext("Assistant")}</span>
      <div class="assistant-text">{markdown(@item.content)}</div>
    </div>
    """
  end

  attr :target, :map, default: nil

  # The entry the conversation was opened for from the block editor.
  defp destination(%{target: nil} = assigns), do: ~H""

  defp destination(assigns) do
    assigns =
      assign(assigns,
        type:
          case Proposals.Codec.schema(assigns.target["content_type"]) do
            {:ok, schema} -> Brando.Blueprint.get_singular(schema)
            :error -> assigns.target["content_type"]
          end,
        url:
          case Proposals.Codec.schema(assigns.target["content_type"]) do
            {:ok, schema} -> admin_url(schema, assigns.target["id"])
            :error -> nil
          end
      )

    ~H"""
    <section class="assistant-destination" id="assistant-destination" aria-label={gettext("Selected entry")}>
      <span class="assistant-destination-label">{gettext("Working on")}</span>
      <dl class="assistant-destination-meta">
        <div class="is-entry">
          <dt>{gettext("Entry")}</dt>
          <dd class="assistant-destination-title">
            <.link :if={@url} navigate={@url}>{@target["title"]}</.link>
            <span :if={!@url}>{@target["title"]}</span>
          </dd>
        </div>
        <div>
          <dt>{gettext("Type")}</dt>
          <dd>{@type}</dd>
        </div>
        <div>
          <dt>{gettext("Block field")}</dt>
          <dd>{field_label(@target["field"])}</dd>
        </div>
        <div :if={@target["language"]}>
          <dt>{gettext("Language")}</dt>
          <dd>{language_label(@target["language"])}</dd>
        </div>
      </dl>
      <p class="assistant-destination-note">
        {gettext(
          "The assistant reads the saved entry. Unsaved changes in the editor are not included; save them first if the assistant should build on them."
        )}
      </p>
    </section>
    """
  end

  attr :conversation, :any, required: true
  attr :media, :map, required: true
  attr :used, :any, default: nil

  defp attachments(assigns) do
    items = (assigns.conversation && assigns.conversation.attachments) || []
    used = assigns.used && Enum.count(items, &used?(assigns.used, &1))
    assigns = assign(assigns, items: items, used_count: used)

    ~H"""
    <div :if={@items != []} class="assistant-attachments">
      <div class="assistant-attachments-header">
        <span>{gettext("Attached to this conversation")}</span>
        <span>{ngettext("%{count} item", "%{count} items", length(@items))}</span>
      </div>
      <ul class="assistant-attachment-grid">
        <li
          :for={item <- @items}
          class={[
            "assistant-attachment",
            !item["id"] && "is-pending",
            @used && used?(@used, item) && "is-used"
          ]}
        >
          <.thumb media={@media} kind={item["kind"]} id={item["id"]} label={item["label"]} />
          <span :if={@used && used?(@used, item)} class="assistant-used" title={gettext("Used in the proposal")}>
            <.icon name="check" />
          </span>
          <span class="assistant-alias">{item["alias"]}</span>
          <span :if={!item["id"]} class="assistant-attachment-status">{gettext("Uploading…")}</span>
          <button
            type="button"
            class="assistant-remove"
            phx-click="detach"
            phx-value-alias={item["alias"]}
            aria-label={gettext("Remove %{alias}", alias: item["alias"])}
          >
            <.icon name="x" />
          </button>
        </li>
      </ul>
      <p :if={@used} class="assistant-attachments-note">
        {gettext("%{used} used in the proposal · %{free} not used", used: @used_count, free: length(@items) - @used_count)}
      </p>
    </div>
    """
  end

  attr :media, :map, required: true
  attr :kind, :any, required: true
  attr :id, :any, required: true
  attr :label, :string, default: nil
  attr :cover, :boolean, default: false, doc: "shown as an entry card's cover, larger than a thumb"

  defp thumb(assigns) do
    asset = Map.get(assigns.media, {to_kind(assigns.kind), assigns.id})
    assigns = assign(assigns, asset: asset, sources: assigns.cover && asset && asset[:cover])

    ~H"""
    <span class={["assistant-thumb", "is-#{@kind}"]}>
      <img
        :if={@sources}
        src={@sources.src}
        srcset={@sources.srcset}
        sizes={@sources.srcset && "(max-width: 760px) 100vw, 704px"}
        style={@sources.style}
        alt={@label || ""}
        loading="lazy"
      />
      <img :if={!@sources && @asset && @asset.url} src={@asset.url} alt={@label || ""} loading="lazy" />
      <.icon :if={!@sources && !(@asset && @asset.url)} name={thumb_icon(@kind)} />
      <span :if={to_string(@kind) == "video"} class="assistant-play" aria-hidden="true"><.icon name="play" /></span>
    </span>
    """
  end

  attr :proposal, :any, required: true
  attr :review, :list, required: true
  attr :replacements, :list, default: [], doc: "the image files it replaces (`ImageReplacement.review/1`)"
  attr :media, :map, required: true
  attr :aliases, :map, default: %{}
  attr :receipt, :any, required: true
  attr :run, :any, default: nil
  attr :error, :any, required: true
  attr :applying, :boolean, required: true
  attr :preview, :any, default: nil
  attr :shared, :boolean, default: false
  attr :publish, :any, default: MapSet.new()
  attr :review_link, :string, default: nil
  attr :share_choice, :list, default: nil
  attr :share_url, :string, default: nil
  attr :origin, :string, default: nil
  attr :connected, :boolean, default: false
  attr :connected_empty?, :boolean, default: false
  attr :unloadable_id, :string, default: nil
  attr :stale, :map, default: nil

  # A proposal of the user's under review that can no longer be loaded, so
  # neither reviewed nor applied: the reason, and Discard.
  defp review(%{proposal: nil, unloadable_id: id} = assigns) when is_binary(id) do
    ~H"""
    <div class="assistant-empty assistant-unloadable" id="assistant-unloadable">
      <span class="assistant-empty-mark is-error" aria-hidden="true"><.icon name="triangle-alert" /></span>
      <h2>{gettext("This proposal cannot be applied")}</h2>
      <div :if={@error} class="assistant-feedback is-error" role="alert">{@error}</div>
      <p>{gettext("None of its changes have been saved. Discard it, then prepare them again.")}</p>
      <div class="assistant-unloadable-actions">
        <button type="button" class="btn btn--danger" phx-click="cancel_proposal" phx-value-id={@unloadable_id}>
          {gettext("Discard")}
        </button>
      </div>
    </div>
    """
  end

  defp review(%{proposal: nil, connected: true} = assigns) do
    ~H"""
    <div class="assistant-empty">
      <span class="assistant-empty-mark" aria-hidden="true"><.icon name="plug" /></span>
      <h2 :if={@connected_empty?}>{gettext("Nothing to review")}</h2>
      <h2 :if={!@connected_empty?}>{gettext("Choose a proposal")}</h2>
      <.stale_notice :if={@stale} stale={@stale} />
      <p :if={@connected_empty?}>
        {gettext(
          "When a tool connected over MCP, such as Claude Code, prepares content changes as you, they appear here for review. Nothing is saved until you apply them."
        )}
      </p>
      <p :if={!@connected_empty?}>
        {gettext("Choose a proposal in the list to review it entry by entry. Nothing is saved until you apply it.")}
      </p>
    </div>
    """
  end

  defp review(%{proposal: nil} = assigns) do
    ~H"""
    <div class="assistant-empty">
      <span class="assistant-empty-mark" aria-hidden="true"><.icon name="file-search" /></span>
      <h2>{gettext("No proposal yet")}</h2>
      <p>
        {gettext(
          "Describe the changes in the conversation. The assistant prepares them here for review, entry by entry, and nothing is saved until you apply them."
        )}
      </p>
    </div>
    """
  end

  defp review(assigns) do
    assigns =
      assign(assigns,
        live: length(assigns.proposal.effects[:live] || []),
        entry_changes: entry_change_count(assigns.proposal.effects),
        problems?: assigns.proposal.problems != [],
        general_problems: Enum.filter(assigns.proposal.problems, &(is_nil(&1[:operation]) and is_nil(&1[:target]))),
        entry_problems: for(entry <- assigns.review, problem <- entry.problems, do: {entry, problem}),
        replacement_problems:
          for(replacement <- assigns.replacements, problem <- replacement.problems, do: {replacement, problem}),
        replaced: length(assigns.replacements),
        can_leave_out?: can_leave_out?(assigns),
        under_review?: under_review?(assigns)
      )

    ~H"""
    <div class={["assistant-proposal", @preview && "is-previewing"]} id={"proposal-#{@proposal.id}"}>
      <div class="assistant-proposal-head">
        <span class="assistant-eyebrow">
          {gettext("Proposal · version %{version}", version: @proposal.version)}
          <span :if={is_nil(@receipt) and @proposal.status in ~w(pending approved) and !match?(%{reason: :applied}, @stale)}>
            · {gettext("not applied")}
          </span>
        </span>
        <h2 :if={!@preview}>{if @stale, do: stale_title(@stale.reason), else: proposal_title(@proposal, @receipt)}</h2>
        <p :if={@proposal.summary && !@preview} class="assistant-summary">{@proposal.summary}</p>
        <div :if={@origin && !@preview} class="ai-proposal assistant-origin" id="assistant-origin">
          <p class="ai-proposal-label"><.icon name="sparkles" />{@origin}</p>
          <p :if={!@shared and @under_review?}>
            {gettext(
              "Prepared outside the admin, as you. Review it here like any proposal: leave out what you do not want, or discard it. To change it, ask the tool again."
            )}
          </p>
          <p :if={!@shared and @under_review? and @proposal.auto_apply_reason} id="assistant-auto-apply-reason">
            {@proposal.auto_apply_reason}
          </p>
        </div>
        <p :if={!@preview} class="assistant-counts">
          <span :for={{count, label} <- counts(@proposal.effects)}><strong>{count}</strong> {label}</span>
        </p>
        <div :if={!@shared and !@preview and @under_review?} class="assistant-share">
          <button :if={!@review_link and !@share_choice} type="button" class="btn" phx-click="share_review">
            <.icon name="user-plus" />{gettext("Share for review")}
          </button>
          <form :if={@share_choice} class="assistant-share-choice" phx-submit="share_review">
            <fieldset>
              <legend>{gettext("Which entries should the link show?")}</legend>
              <label :for={entry <- @review} class="assistant-check">
                <input type="checkbox" name="keys[]" value={entry.key} checked={entry.key in @share_choice} />
                <span>{entry.title}</span>
                <small>{entry.content_type}</small>
              </label>
            </fieldset>
            <div>
              <button type="submit" class="btn">
                <.icon name="link" />{gettext("Create link")}
              </button>
              <button type="button" class="btn btn--quiet" phx-click="cancel_share">{gettext("Cancel")}</button>
            </div>
          </form>
          <div :if={@review_link} class="assistant-share-link">
            <label for="assistant-review-link">{gettext("Colleagues with access to the admin can review it for a day:")}</label>
            <input id="assistant-review-link" type="text" readonly value={@review_link} />
          </div>
        </div>
      </div>

      <div :if={@error} class="assistant-feedback is-error" role="alert">{@error}</div>

      <.stale_notice :if={@stale} stale={@stale} />

      <div
        :if={@problems? and !@receipt and @proposal.status != "undone"}
        class="assistant-feedback is-warning"
        role="status"
      >
        <p>{gettext("This proposal cannot be applied yet. Ask the assistant to adjust it.")}</p>
        <ul class="assistant-feedback-problems">
          <li :for={{entry, problem} <- @entry_problems}>
            <a href={"#card-#{entry.key}"}>{entry.title}</a> {problem.message}
          </li>
          <li :for={{replacement, problem} <- @replacement_problems}>
            <a href={"#replacement-#{replacement.old.id}"}>{replacement_title(replacement)}</a> {problem.message}
          </li>
          <li :for={problem <- @general_problems}>{problem.message}</li>
        </ul>
      </div>

      <div :if={@receipt} class="assistant-feedback is-success" role="status">
        <p>{gettext("The changes are saved. Pages are re-rendered in the background.")}</p>
        <ul class="assistant-receipt">
          <li :for={item <- @review}>
            <.link :if={item[:saved_url] || item[:admin_url]} navigate={item[:saved_url] || item.admin_url}>
              {item.title}
            </.link>
            <span :if={!(item[:saved_url] || item[:admin_url])}>{item.title}</span>
            <span class="badge" data-testid="assistant-receipt-badge">{receipt_badge(item, @receipt)}</span>
          </li>
          <li :for={replacement <- @replacements}>
            <span>{replacement_title(replacement)}</span>
            <span class="badge" data-testid="assistant-receipt-badge">{gettext("File replaced")}</span>
          </li>
        </ul>
        <p :if={@replaced > 0 and @proposal.status == "applied"}>
          {gettext("A replaced image file cannot be undone, so this proposal has no undo.")}
        </p>
        <button
          :if={@proposal.status == "applied" and @replaced == 0 and is_nil(@stale)}
          type="button"
          class="btn assistant-undo"
          phx-click="undo"
          data-confirm={gettext("Undo the proposal? Each entry goes back to how it was before, and new entries are deleted.")}
        >
          <.icon name="undo-2" />{gettext("Undo")}
        </button>
        <p :if={@proposal.status == "undone"}>{gettext("Undone: the entries are back to how they were.")}</p>
      </div>

      <.page_preview
        :if={@preview}
        preview={@preview}
        review={@review}
        media={@media}
        aliases={@aliases}
        share_url={@share_url}
        shareable?={page_shareable?(@proposal) and is_nil(@stale) and !expired?(@proposal)}
      />

      <div :if={!@preview and @replacements != []} class="assistant-section-head">
        <h3>{gettext("Image files")}</h3>
      </div>
      <div :if={!@preview and @replacements != []} class="assistant-cards">
        <.replacement
          :for={replacement <- @replacements}
          replacement={replacement}
          can_leave_out?={@can_leave_out?}
          applied={!is_nil(@receipt)}
        />
      </div>

      <div :if={!@preview and (@review != [] or @replacements == [])} class="assistant-section-head">
        <h3>{gettext("Changes by entry")}</h3>
      </div>
      <div :if={!@preview} class="assistant-cards">
        <article
          :for={entry <- @review}
          class={["assistant-card", entry.problems != [] && "has-problems"]}
          id={"card-#{entry.key}"}
        >
          <div :if={entry.media != [] and adds_content?(entry)} class="assistant-card-cover">
            <.thumb media={@media} kind={elem(hd(entry.media), 0)} id={elem(hd(entry.media), 1)} cover />
            <span class="assistant-cover-label">{media_label(media_map(hd(entry.media)), @aliases, @media)}</span>
          </div>
          <div class="assistant-card-body">
            <header>
              <span class="assistant-card-type">{entry.content_type}</span>
              <span class={["badge", action_tone(entry.action)]} data-testid={"assistant-action-#{entry.action}"}>
                {action_label(entry.action)}
              </span>
            </header>
            <h4>
              <.link :if={entry.admin_url} navigate={entry.admin_url}>{entry.title}</.link>
              <span :if={!entry.admin_url}>{entry.title}</span>
            </h4>
            <button
              :if={entry.preview? and @under_review? and entry.action != :source}
              type="button"
              class="btn assistant-card-preview"
              phx-click="preview"
              phx-value-key={entry.key}
            >
              <.icon name="eye" />{gettext("Preview proposed page")}
            </button>

            <div :if={entry.placeholders != []} class="assistant-placeholders">
              <strong>
                <.icon name="square-pen" />
                {ngettext(
                  "%{count} place needs your input",
                  "%{count} places need your input",
                  length(entry.placeholders)
                )}
              </strong>
              <p>
                {gettext("The assistant marked what it could not know with [[ ]]. Fill it in on the entry before publishing.")}
              </p>
              <ul>
                <li :for={placeholder <- entry.placeholders}>
                  <span>{placeholder.where}</span>
                  <mark>{placeholder.text}</mark>
                </li>
              </ul>
            </div>

            <ul class="assistant-changes">
              <li :for={change <- entry.changes} class={change[:operations] && @can_leave_out? && "can-leave-out"}>
                <.change change={change} aliases={@aliases} media={@media} applied={!is_nil(@receipt)} />
                <button
                  :if={change[:operations] && @can_leave_out?}
                  type="button"
                  class="assistant-leave-out"
                  phx-click="leave_out"
                  phx-value-operations={Enum.join(change.operations, ",")}
                  phx-value-subject={change_subject(change)}
                  title={gettext("Leave this change out of the proposal")}
                >
                  <.icon name="x" /><span>{gettext("Leave out")}</span>
                </button>
              </li>
            </ul>

            <ul :if={entry.problems != []} class="assistant-problems">
              <li :for={problem <- entry.problems}><.icon name="triangle-alert" />{problem.message}</li>
            </ul>

            <div :if={(entry[:languages] || []) != []} class="assistant-languages">
              <span>{gettext("Other languages")}</span>
              <ul>
                <li :for={version <- entry.languages} class={"is-#{version.state}"}>
                  <strong>{language_label(version.language)}</strong>
                  <span>{language_state(version.state)}</span>
                </li>
              </ul>
            </div>

            <label :if={!@shared and @under_review? and publishable?(entry)} class="assistant-check assistant-publish">
              <input
                type="checkbox"
                phx-click="toggle_publish"
                phx-value-key={entry.key}
                disabled={entry.placeholders != []}
                checked={MapSet.member?(@publish, entry.key) and entry.placeholders == []}
              />
              {gettext("Publish when applied")}
            </label>
          </div>

          <footer>
            <.address entry={entry} />
          </footer>
        </article>
      </div>

      <div :if={!@shared and @under_review?} class="assistant-apply-bar">
        <div class="assistant-apply-summary">
          <strong>{entry_summary(@proposal.effects)}</strong>
          <span :if={@entry_changes > 0 or @replaced == 0}>{block_summary(@proposal.effects)}</span>
        </div>
        <div class="assistant-apply-actions">
          <button
            type="button"
            class="btn btn--lg btn--quiet btn--danger"
            phx-click="cancel_proposal"
            phx-value-id={@proposal.id}
          >
            {gettext("Discard")}
          </button>
          <button
            :if={@proposal.conversation_id}
            type="button"
            class="btn btn--lg"
            phx-click={JS.focus(to: "#assistant-input")}
          >
            {gettext("Adjust")}
          </button>
          <button
            type="button"
            class="btn btn--lg btn--primary assistant-apply"
            phx-click="apply"
            phx-value-id={@proposal.id}
            phx-value-version={@proposal.version}
            disabled={@problems? or @applying}
            phx-disable-with={gettext("Applying…")}
          >
            {apply_label(@entry_changes, @live, @replaced)}<.icon name="arrow-right" />
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :replacement, :map, required: true
  attr :can_leave_out?, :boolean, default: false
  attr :applied, :boolean, default: false

  # An image whose file the proposal replaces: the file it has and the one
  # it takes, side by side as they were prepared, and every entry that shows
  # it, since they all change.
  defp replacement(assigns) do
    assigns =
      assign(assigns,
        total: length(assigns.replacement.entries) + assigns.replacement.hidden
      )

    ~H"""
    <article
      class={["assistant-card assistant-replacement", @replacement.problems != [] && "has-problems"]}
      id={"replacement-#{@replacement.old.id}"}
    >
      <div class="assistant-card-body">
        <header>
          <span class="assistant-card-type">{gettext("Image")} #{@replacement.old.id}</span>
          <span class="assistant-replacement-actions">
            <button
              :if={@can_leave_out?}
              type="button"
              class="assistant-leave-out"
              phx-click="leave_out"
              phx-value-operations={Enum.join(@replacement.operations, ",")}
              phx-value-subject={gettext("replacing the file of image %{id}", id: @replacement.old.id)}
              title={gettext("Leave this change out of the proposal")}
            >
              <.icon name="x" /><span>{gettext("Leave out")}</span>
            </button>
            <span class="badge badge--ai" data-testid="assistant-action-replace-file">
              {if(@applied, do: gettext("File replaced"), else: gettext("Replace file"))}
            </span>
          </span>
        </header>
        <h4>{replacement_title(@replacement)}</h4>

        <div class="assistant-replacement-files">
          <.replacement_file
            file={@replacement.old}
            label={if(@applied, do: gettext("Before"), else: gettext("Now"))}
            class="is-old"
          />
          <span class="assistant-replacement-arrow" aria-hidden="true"><.icon name="arrow-right" /></span>
          <.replacement_file
            file={@replacement.new}
            label={if(@applied, do: gettext("After"), else: gettext("Proposed"))}
            class="is-new"
          />
        </div>

        <p class="assistant-replacement-keeps">
          {gettext(
            "The image keeps its id, title, alt text, credits, focal point and folder. Its sizes are made again from the new file."
          )}
        </p>

        <div :if={@replacement.proportions_differ?} class="assistant-feedback is-warning" role="status">
          {gettext(
            "The proportions differ. The focal point and every crop carry over unchanged, so check how the image is framed where it is used."
          )}
        </div>

        <div class="assistant-replacement-uses">
          <strong :if={@total > 0}>
            {ngettext("Changes %{count} entry that shows it", "Changes %{count} entries that show it", @total)}
          </strong>
          <strong :if={@total == 0}>{gettext("No entry shows it")}</strong>
          <ul :if={@total > 0}>
            <li :for={entry <- @replacement.entries}>
              <.link :if={entry.url} navigate={entry.url}>{entry.label}</.link>
              <span :if={!entry.url}>{entry.label}</span>
              <small>{entry.type}</small>
            </li>
            <li :if={@replacement.hidden > 0} class="is-hidden">
              {ngettext("%{count} entry you cannot see", "%{count} entries you cannot see", @replacement.hidden)}
            </li>
          </ul>
        </div>

        <ul :if={@replacement.problems != []} class="assistant-problems">
          <li :for={problem <- @replacement.problems}><.icon name="triangle-alert" />{problem.message}</li>
        </ul>
      </div>
    </article>
    """
  end

  attr :file, :map, required: true
  attr :label, :string, required: true
  attr :class, :string, default: nil

  defp replacement_file(assigns) do
    assigns = assign(assigns, :src, replacement_src(assigns.file.image))

    ~H"""
    <figure class={["assistant-replacement-file", @class]}>
      <span class="assistant-replacement-frame">
        <img
          :if={@src}
          src={@src}
          width={@file.width}
          height={@file.height}
          alt=""
          loading="lazy"
        />
        <.icon :if={!@src} name="image" />
      </span>
      <figcaption>
        <span class="assistant-replacement-label">{@label}</span>
        <span :if={@file.name} class="assistant-replacement-name" title={@file.name}>{@file.name}</span>
        <span class="assistant-replacement-meta">
          {Enum.join(Enum.reject([dimensions(@file), @file.type], &is_nil/1), " · ")}
        </span>
      </figcaption>
    </figure>
    """
  end

  defp replacement_title(%{old: %{name: name, id: id}}),
    do: name || gettext("Image #%{id}", id: id)

  defp dimensions(%{width: width, height: height}) when is_integer(width) and is_integer(height),
    do: "#{width} × #{height}"

  defp dimensions(_file), do: nil

  # Uncropped, so the proportions show; the original while it has no sizes.
  defp replacement_src(nil), do: nil

  defp replacement_src(image) do
    image |> Sources.candidates(uncropped: true) |> Sources.src(480) || image_url(image)
  rescue
    _ -> nil
  end

  attr :entry, :map, required: true

  # Where the entry is on the site: the published page, opened in a new tab,
  # or, for a draft, its preview. The address is the saved entry's, so after
  # apply it is the page as it now is.
  defp address(assigns) do
    address = assigns.entry[:address]
    published? = if address, do: address.published?, else: assigns.entry.live?
    url = address && address.published? && address.url
    {url_start, url_end} = if url, do: split_url(url), else: {nil, nil}

    assigns =
      assign(assigns,
        published?: published?,
        url: url,
        url_start: url_start,
        url_end: url_end,
        preview?: assigns.entry.preview? and not is_nil(assigns.entry[:saved_target] || assigns.entry.admin_url)
      )

    ~H"""
    <span :if={@published?} class="assistant-live"><.icon name="globe" />{gettext("Live page")}</span>
    <a
      :if={@url}
      class="assistant-address"
      href={@url}
      target="_blank"
      rel="noopener"
      title={@url}
      aria-label={gettext("Open %{url} in a new tab", url: @url)}
    >
      <span class="assistant-address-start">{@url_start}</span><span class="assistant-address-end">{@url_end}</span>
      <.icon name="external-link" />
    </a>
    <span :if={!@published? and @entry.action == :create and !@entry[:saved_target]} class="assistant-draft">
      <.icon name="lock" />{gettext("New draft")}
    </span>
    <span :if={!@published? and (@entry.action != :create or @entry[:saved_target])} class="assistant-draft">
      <.icon name="lock" />{gettext("Not published")}
    </span>
    <button
      :if={!@published? and @preview?}
      type="button"
      class="assistant-link-button assistant-saved-preview"
      phx-click="preview_saved"
      phx-value-key={@entry.key}
    >
      {gettext("Open the saved version")}<.icon name="external-link" />
    </button>
    """
  end

  # Shown as an address bar shows it, without the scheme (the link and its
  # title keep the whole URL). A long one is cut in the middle: the host and
  # the end of the path are what identify it.
  defp split_url(url) do
    text = String.replace(url, ~r{^https?://}, "")
    String.split_at(text, max(String.length(text) - 18, 0))
  end

  attr :preview, :map, required: true
  attr :review, :list, required: true
  attr :media, :map, required: true
  attr :aliases, :map, default: %{}
  attr :share_url, :string, default: nil
  attr :shareable?, :boolean, default: false

  defp page_preview(assigns) do
    assigns = assign(assigns, :entry, Enum.find(assigns.review, &(&1.key == assigns.preview.key)))

    ~H"""
    <section class="assistant-preview" aria-labelledby="assistant-preview-title">
      <div class="assistant-preview-head">
        <button type="button" class="assistant-link-button assistant-back" phx-click="close_preview">
          <.icon name="arrow-left" />{gettext("All changes")}
        </button>
        <h3 id="assistant-preview-title">{gettext("Page preview")}</h3>
        <p>{gettext("The proposed content in the site's own templates. Nothing is saved.")}</p>
      </div>

      <nav class="assistant-preview-tabs" aria-label={gettext("Entries in this proposal")}>
        <button
          :for={entry <- @review}
          :if={entry.action != :source}
          type="button"
          phx-click="preview"
          phx-value-key={entry.key}
          aria-current={entry.key == @preview.key && "true"}
        >
          <.thumb :if={entry.media != []} media={@media} kind={elem(hd(entry.media), 0)} id={elem(hd(entry.media), 1)} />
          <span>
            <strong>{entry.title}</strong>
            <small>{tab_summary(entry)}</small>
          </span>
        </button>
      </nav>

      <div class="assistant-preview-controls">
        <div class="pill-tabs pill-tabs--small assistant-segmented" role="group" aria-label={gettext("Version")}>
          <button
            :for={{value, label} <- [{"before", gettext("Before")}, {"proposed", gettext("Proposed")}]}
            type="button"
            phx-click="preview_version"
            phx-value-version={value}
            aria-pressed={to_string(@preview.version == value)}
          >
            {label}
          </button>
        </div>
        <div
          :if={@entry && length(@entry.preview_targets) > 1}
          class="pill-tabs pill-tabs--small assistant-segmented"
          role="group"
          aria-label={gettext("View")}
        >
          <button
            :for={{name, label} <- @entry.preview_targets}
            type="button"
            phx-click="preview_target"
            phx-value-target={name}
            aria-pressed={to_string((@preview.target || default_target(@entry)) == name)}
          >
            {label}
          </button>
        </div>
        <div class="assistant-preview-options">
          <div class="pill-tabs pill-tabs--small assistant-segmented" role="group" aria-label={gettext("Viewport")}>
            <button
              :for={
                {value, label, icon} <- [
                  {"desktop", gettext("Desktop"), "monitor"},
                  {"mobile", gettext("Mobile"), "smartphone"}
                ]
              }
              type="button"
              phx-click="preview_viewport"
              phx-value-viewport={value}
              aria-pressed={to_string(@preview.viewport == value)}
            >
              <.icon name={icon} />{label}
            </button>
          </div>
          <label class="assistant-check">
            <input
              type="checkbox"
              phx-click="toggle_highlight"
              checked={@preview.show}
              disabled={@preview.version == "before"}
            />
            {gettext("Show changes")}
          </label>
        </div>
      </div>

      <div class={["assistant-frame", "is-#{@preview.viewport}"]}>
        <div class="assistant-frame-bar">
          <span class="assistant-frame-dots" aria-hidden="true"><i></i><i></i><i></i></span>
          <span class="assistant-frame-url">
            <.icon name="lock" />{frame_url(@entry)}
          </span>
          <span class={["assistant-frame-version", @preview.version == "proposed" && "is-proposed"]}>
            {if @preview.version == "before", do: gettext("Saved version"), else: gettext("Proposed")}
          </span>
          <a
            :if={match?({:ok, _}, @preview.frame)}
            class="assistant-frame-action"
            href={"/__livepreview?key=#{elem(@preview.frame, 1)}&mode=standalone"}
            target="_blank"
            rel="noopener"
          >
            <.icon name="external-link" />{gettext("Open in a new tab")}
          </a>
          <button
            :if={@shareable? and @preview.version == "proposed" and match?({:ok, _}, @preview.frame)}
            type="button"
            class="assistant-frame-action"
            phx-click="share_page"
          >
            <.icon name="link" />{gettext("Share a link")}
          </button>
        </div>
        <div :if={@share_url} class="assistant-share-link">
          <label for="assistant-page-link">
            {ngettext(
              "Anyone with this link can see the proposed page for %{count} day:",
              "Anyone with this link can see the proposed page for %{count} days:",
              @share_url.days
            )}
          </label>
          <input id="assistant-page-link" type="text" readonly value={@share_url.url} />
          <a href={@share_url.url} target="_blank" rel="noopener">{gettext("Open")}</a>
        </div>
        <.frame preview={@preview} entry={@entry} />
      </div>

      <ul :if={@entry} class="assistant-changes assistant-preview-summary">
        <li :for={change <- @entry.changes}>
          <.change change={change} aliases={@aliases} media={@media} />
        </li>
      </ul>
    </section>
    """
  end

  attr :preview, :map, required: true
  attr :entry, :any, required: true

  defp frame(%{preview: %{frame: {:ok, key}}} = assigns) do
    assigns =
      assign(assigns,
        key: key,
        highlight: if(assigns.preview.version == "proposed" and assigns.entry, do: assigns.entry.highlight, else: [])
      )

    ~H"""
    <div class="assistant-frame-viewport">
      <iframe
        id={"assistant-preview-frame-#{@key}"}
        src={"/__livepreview?key=#{@key}"}
        sandbox={Brando.Plug.LivePreview.sandbox_flags()}
        title={gettext("Page preview of %{title}", title: @entry && @entry.title)}
        phx-hook="Brando.ProposalPreview"
        data-highlight={Jason.encode!(@highlight)}
        data-show={to_string(@preview.show)}
        data-viewport={@preview.viewport}
      ></iframe>
    </div>
    """
  end

  defp frame(%{preview: %{frame: :pending}} = assigns) do
    ~H"""
    <div class="assistant-frame-viewport"></div>
    """
  end

  defp frame(%{preview: %{frame: :not_created}} = assigns) do
    ~H"""
    <div class="assistant-frame-state">
      <.icon name="file-plus" />
      <p>{gettext("This page has not been created yet. Switch to Proposed to see it.")}</p>
    </div>
    """
  end

  defp frame(%{preview: %{frame: :no_preview_target}} = assigns) do
    ~H"""
    <div class="assistant-frame-state">
      <.icon name="eye-off" />
      <p>{gettext("Page preview is not configured for this content type. Review the changes in the entry card.")}</p>
    </div>
    """
  end

  defp frame(%{preview: %{frame: :problems}} = assigns) do
    ~H"""
    <div class="assistant-frame-state">
      <.icon name="shield-alert" />
      <p>
        {gettext(
          "The page is shown once the proposal has no problems. Leave out the changes with problems, or ask for new ones."
        )}
      </p>
    </div>
    """
  end

  defp frame(%{preview: %{frame: {:error, message}}} = assigns) do
    assigns = assign(assigns, :message, message)

    ~H"""
    <div class="assistant-frame-state is-error" role="alert">
      <.icon name="triangle-alert" />
      <p>{gettext("The page could not be rendered: %{message}", message: @message)}</p>
      <button type="button" class="btn" phx-click="preview" phx-value-key={@preview.key}>
        {gettext("Try again")}
      </button>
    </div>
    """
  end

  attr :change, :map, required: true
  attr :aliases, :map, default: %{}
  attr :media, :map, default: %{}
  # After apply the entry already holds the new block, so the outline's
  # neighbour would be the block itself; the placement text stays true.
  attr :applied, :boolean, default: false

  defp change(%{change: %{type: :create}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Create the entry as a draft")}</span>
    <dl class="assistant-fields">
      <div :for={field <- @change.fields}>
        <dt>{field.name}</dt>
        <dd>
          <span :if={field.media} class="assistant-inline-media">
            <.thumb media={@media} kind={field.media.kind} id={field.media.id} />{media_label(field.media, @aliases, @media)}
          </span>
          <span :if={!field.media}>{to_string(field.value)}</span>
        </dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :create_translation}} = assigns) do
    ~H"""
    <span class="assistant-change-title" data-testid="assistant-create-translation">
      {if @change.source.title,
        do:
          gettext("Create the %{language} version of %{title}",
            language: language_label(@change.language),
            title: @change.source.title
          ),
        else: gettext("Create the %{language} version of its source", language: language_label(@change.language))}
    </span>
    <p class="assistant-placement">
      {gettext(
        "A copy of the source in its translation group, not published. Its texts are marked to translate, and its structure follows the source."
      )}
    </p>
    """
  end

  # Each unit's source text above its translation, so one can be checked
  # against the other; a unit kept as it is shows the text it keeps, and
  # says so. A review unit whose source's text before the change is known
  # shows it struck through above the source's text now, and the
  # translation's text before above its new one.
  defp change(%{change: %{type: :translate}} = assigns) do
    ~H"""
    <span class="assistant-change-title" data-testid="assistant-translate">
      {ngettext(
        "Translate %{count} text into %{language}",
        "Translate %{count} texts into %{language}",
        length(@change.units),
        language: language_label(@change.language)
      )}
    </span>
    <dl class="assistant-fields assistant-translation">
      <div :for={unit <- @change.units} data-key={unit.key} data-reviewed={to_string(unit.reviewed?)}>
        <dt>{unit.label}</dt>
        <dd>
          <span
            :if={unit[:source_previous] not in [nil, ""]}
            class="assistant-translation-source"
            lang={@change.source_language}
          >
            <del>{unit.source_previous}</del>
          </span>
          <span :if={unit.source not in [nil, ""]} class="assistant-translation-source" lang={@change.source_language}>
            {unit.source}
          </span>
          <del :if={unit[:before] not in [nil, ""]} lang={@change.language}>{unit.before}</del>
          <ins :if={!unit.reviewed?} lang={@change.language}>{unit.text}</ins>
          <span :if={unit.reviewed? and unit.text not in [nil, ""]} lang={@change.language}>{unit.text}</span>
          <span :if={unit.reviewed?} class="assistant-translation-kept">{gettext("Kept as it is")}</span>
        </dd>
      </div>
    </dl>
    <p :if={pending_note(@change[:pending])} class="assistant-placement" data-testid="assistant-translate-pending">
      {pending_note(@change[:pending])}
    </p>
    """
  end

  # Saving a translation's pending version as it is: what it takes from its
  # source, counted when the proposal was prepared, and the texts it leaves.
  defp change(%{change: %{type: :sync_translation}} = assigns) do
    ~H"""
    <span class="assistant-change-title" data-testid="assistant-sync-translation">
      {if @change.language,
        do: gettext("Update the %{language} version from its source", language: language_label(@change.language)),
        else: gettext("Update the translation from its source")}
    </span>
    <p class="assistant-placement">{sync_takes(@change.takes)}</p>
    <p :if={@change.takes.left > 0} class="assistant-placement" data-testid="assistant-sync-left">
      {ngettext(
        "%{count} change in a block field its main form does not show stays open.",
        "%{count} changes in block fields its main form does not show stay open.",
        @change.takes.left
      )}
    </p>
    <p :if={sync_note(@change) != ""} class="assistant-placement">{sync_note(@change)}</p>
    """
  end

  defp change(%{change: %{type: :fields}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Change fields")}</span>
    <dl class="assistant-fields">
      <div :for={field <- @change.fields}>
        <dt>{field.name}</dt>
        <dd>
          <del :if={field.before not in [nil, ""]}>{to_string(field.before)}</del>
          <ins :if={!field.media}>{to_string(field.value)}</ins>
          <span :if={field.media} class="assistant-inline-media">
            <.thumb media={@media} kind={field.media.kind} id={field.media.id} />{media_label(field.media, @aliases, @media)}
          </span>
        </dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :insert_block}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Add a %{module} block", module: @change.module || gettext("module"))}</span>
    <div :if={!@applied and @change.placement} class="assistant-outline" aria-label={@change.placement.text}>
      <span :if={@change.placement.position == :before} class="is-new">+ {@change.module}</span>
      <span :if={@change.placement.position == :before} class="assistant-outline-arrow" aria-hidden="true">→</span>
      <span :if={@change.placement.anchor} class="is-anchor" title={@change.placement.anchor.excerpt}>
        {@change.placement.anchor.module}
      </span>
      <span :if={is_nil(@change.placement.anchor)} class="is-anchor is-empty">{gettext("Empty field")}</span>
      <span :if={@change.placement.position != :before} class="assistant-outline-arrow" aria-hidden="true">→</span>
      <span :if={@change.placement.position != :before} class="is-new">+ {@change.module}</span>
    </div>
    <p :if={@change.placement} class="assistant-placement">{@change.placement.text}</p>
    <dl
      :if={@change.texts != [] or @change.values != [] or @change.media != [] or @change.settings != []}
      class="assistant-fields"
    >
      <div :for={media <- @change.media}>
        <dt>{humanize(media.ref)}</dt>
        <dd class="assistant-inline-media">
          <.thumb media={@media} kind={media.kind} id={media.id} />{media_label(media, @aliases, @media)}
        </dd>
      </div>
      <div :for={text <- @change.texts}>
        <dt>{humanize(text.ref)}</dt><dd>{text.text}</dd>
      </div>
      <div :for={value <- @change.values}>
        <dt>{value.label || humanize(value.name)}</dt>
        <dd>
          <span :if={value.media} class="assistant-inline-media">
            <.thumb media={@media} kind={value.media.kind} id={value.media.id} />
          </span>
          <span :if={value.value not in [nil, ""]}>{to_string(value.value)}</span>
        </dd>
      </div>
      <div :for={setting <- @change.settings}>
        <dt>{humanize(setting.ref)} · {Brando.Content.Transfer.Labels.field(setting.name)}</dt>
        <dd>{to_string(setting.value)}</dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :block_media}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Replace media in %{block}", block: @change.block)}</span>
    <dl class="assistant-fields">
      <div :if={@change[:replaces] not in [nil, []]} class="is-before">
        <dt>{gettext("Now")}</dt>
        <dd>
          <del :for={media <- @change.replaces} class="assistant-inline-media">
            <.thumb media={@media} kind={media.kind} id={media.id} />{media_label(media, @aliases, @media)}
          </del>
        </dd>
      </div>
      <div>
        <dt>{if @change[:replaces] not in [nil, []], do: gettext("Proposed"), else: humanize(@change.ref)}</dt>
        <dd>
          <span :for={media <- @change.media} class="assistant-inline-media">
            <.thumb media={@media} kind={media.kind} id={media.id} />{media_label(media, @aliases, @media)}
          </span>
        </dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :block_text}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Rewrite text in %{block}", block: @change.block)}</span>
    <dl class="assistant-fields">
      <div>
        <dt>{humanize(@change.ref)}</dt>
        <dd><del :if={@change.before not in [nil, ""]}>{@change.before}</del> <ins>{@change.text}</ins></dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :block_values}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Change settings of %{block}", block: @change.block)}</span>
    <dl class="assistant-fields">
      <div :for={media <- @change.context}>
        <dt>{humanize(media.ref)}</dt>
        <dd class="assistant-inline-media"><.thumb media={@media} kind={media.kind} id={media.id} /></dd>
      </div>
      <div :for={value <- @change.values}>
        <dt>{value.label || humanize(value.name)}</dt>
        <dd>
          <del :if={value.before not in [nil, ""] and value.before != value.value}>{to_string(value.before)}</del>
          <span :if={value.media} class="assistant-inline-media">
            <.thumb media={@media} kind={value.media.kind} id={value.media.id} />
          </span>
          <ins :if={value.value not in [nil, ""]}>{to_string(value.value)}</ins>
        </dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :order}} = assigns) do
    ~H"""
    <span class="assistant-change-title">
      {if @change.parent,
        do: gettext("New order in %{block}", block: @change.parent),
        else: gettext("New order of the blocks")}
    </span>
    <ol class="assistant-order">
      <li :for={item <- @change.items} class={[item.moved? && "is-moved", item.new? && "is-new"]}>
        <span :if={item.media != []} class="assistant-inline-media">
          <.thumb media={@media} kind={hd(item.media).kind} id={hd(item.media).id} />
        </span>
        <span class="assistant-order-name">
          <strong>{item.name}</strong> <span :if={item.excerpt}>{item.excerpt}</span>
        </span>
        <span :for={value <- item.values} class={["assistant-order-value", value.changed? && "is-changed"]}>
          {value.label}: {to_string(value.value)}
        </span>
        <span :if={item.copy?} class="assistant-order-mark">{gettext("Copy")}</span>
        <span :if={item.new? and !item.copy?} class="assistant-order-mark">{gettext("New")}</span>
        <span :if={item.moved? and !item.new?} class="assistant-order-mark">{gettext("Moved")}</span>
      </li>
    </ol>
    """
  end

  defp change(%{change: %{type: type}} = assigns) when type in [:ref_config, :block_details] do
    ~H"""
    <span class="assistant-change-title">
      {if @change.type == :ref_config,
        do: gettext("Change %{ref} settings in %{block}", ref: humanize(@change.ref), block: @change.block),
        else: gettext("Change the details of %{block}", block: @change.block)}
    </span>
    <dl class="assistant-fields">
      <div :for={media <- @change[:context] || []}>
        <dt>{humanize(media.ref)}</dt>
        <dd class="assistant-inline-media"><.thumb media={@media} kind={media.kind} id={media.id} /></dd>
      </div>
      <div :for={setting <- @change.settings}>
        <dt>{humanize(setting.name)}</dt>
        <dd>
          <del :if={setting.before not in [nil, ""] and to_string(setting.before) != to_string(setting.value)}>
            {to_string(setting.before)}
          </del>
          <ins>{if setting.value == "", do: gettext("(cleared)"), else: to_string(setting.value)}</ins>
        </dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :block_table}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Replace the table in %{block}", block: @change.block)}</span>
    <p :if={@change.before} class="assistant-placement">
      {ngettext("It has %{count} row now.", "It has %{count} rows now.", @change.before)}
    </p>
    <ol class="assistant-order">
      <li :for={row <- @change.rows}><span class="assistant-order-name">{row}</span></li>
    </ol>
    """
  end

  defp change(%{change: %{type: :block_selection}} = assigns) do
    ~H"""
    <span class="assistant-change-title">{gettext("Choose the entries shown in %{block}", block: @change.block)}</span>
    <dl class="assistant-fields">
      <div :if={@change.before not in [nil, []]}>
        <dt>{gettext("Now")}</dt>
        <dd><del>{Enum.join(@change.before, ", ")}</del></dd>
      </div>
      <div>
        <dt>{gettext("Proposed")}</dt>
        <dd><ins>{Enum.join(@change.entries, ", ")}</ins></dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :copy_out}} = assigns) do
    ~H"""
    <span class="assistant-change-title">
      {gettext("Copy %{block} to %{entry}", block: @change.block, entry: @change.destination)}
    </span>
    <p class="assistant-placement">{gettext("The original stays here.")}</p>
    """
  end

  defp change(%{change: %{type: :block_active}} = assigns) do
    ~H"""
    <span class={["assistant-change-title", !@change.active && "is-removal"]}>
      {cond do
        @change.ref && @change.active ->
          gettext("Turn on %{ref} in %{block}", ref: humanize(@change.ref), block: @change.block)

        @change.ref ->
          gettext("Turn off %{ref} in %{block}", ref: humanize(@change.ref), block: @change.block)

        @change.active ->
          gettext("Turn on %{block}", block: @change.block)

        true ->
          gettext("Turn off %{block}", block: @change.block)
      end}
    </span>
    <p class="assistant-placement">
      {if @change.active,
        do: gettext("It is shown on the page again."),
        else: gettext("It is kept, but not shown on the page.")}
    </p>
    <dl :if={@change.context != []} class="assistant-fields">
      <div :for={media <- @change.context}>
        <dt>{humanize(media.ref)}</dt>
        <dd class="assistant-inline-media"><.thumb media={@media} kind={media.kind} id={media.id} /></dd>
      </div>
    </dl>
    """
  end

  defp change(%{change: %{type: :delete_block}} = assigns) do
    ~H"""
    <span class="assistant-change-title is-removal">{gettext("Remove %{block}", block: @change.block)}</span>
    <p :if={@change.children > 0} class="assistant-placement">
      {ngettext("Its %{count} nested block is removed too.", "Its %{count} nested blocks are removed too.", @change.children)}
    </p>
    <dl :if={@change.context != []} class="assistant-fields">
      <div :for={media <- @change.context}>
        <dt>{humanize(media.ref)}</dt>
        <dd class="assistant-inline-media"><.thumb media={@media} kind={media.kind} id={media.id} /></dd>
      </div>
    </dl>
    """
  end

  # Applying a translate operation saves the translation's whole pending
  # version, as its form's save does: what its source changed comes along,
  # and the texts this proposal does not answer stay to translate.
  defp pending_note(%{open: open, structure?: structure?, live?: live?}) when open > 0 or structure? do
    structure =
      cond do
        structure? and live? ->
          gettext(
            "Applying also saves the blocks and media its source added or changed since the last save, with their texts in the source's language until they are translated, and they go to the live page."
          )

        structure? ->
          gettext(
            "Applying also saves the blocks and media its source added or changed since the last save, with their texts in the source's language until they are translated."
          )

        true ->
          nil
      end

    texts =
      if open > 0,
        do: ngettext("%{count} other text is left to translate.", "%{count} other texts are left to translate.", open)

    Enum.join(Enum.reject([structure, texts], &is_nil/1), " ")
  end

  defp pending_note(_pending), do: nil

  defp sync_takes(%{links: 0, media: 0, values: 0}),
    do: gettext("Takes the blocks its source added, moved or removed since the last save.")

  defp sync_takes(%{links: links, media: media, values: values}) do
    taken =
      Enum.reject(
        [
          links > 0 &&
            ngettext(
              "%{count} link now pointing at this language's version",
              "%{count} links now pointing at this language's versions",
              links
            ),
          media > 0 &&
            ngettext("%{count} media selection from the source", "%{count} media selections from the source", media),
          values > 0 && ngettext("%{count} source-controlled value", "%{count} source-controlled values", values)
        ],
        &(&1 == false)
      )

    gettext("Takes %{changes}.", changes: Enum.join(taken, ", "))
  end

  # The texts the save leaves to translate, those a translate beside it
  # answers left out (`Review`)
  defp sync_note(change) do
    texts =
      if change.open not in [nil, 0],
        do: ngettext("Leaves %{count} text to translate.", "Leaves %{count} texts to translate.", change.open)

    live = if change.live?, do: gettext("The published page changes when this is applied.")
    [texts, live] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  ## Events

  def handle_event("draft", %{"message" => text}, socket), do: {:noreply, assign(socket, :draft, text)}

  def handle_event("send", %{"message" => text}, socket) do
    user = socket.assigns.current_user

    with {:ok, conversation} <- ensure_conversation(socket),
         {:ok, run} <-
           Agent.send_message(conversation.id, text, user, sandbox: self()) do
      socket =
        if socket.assigns.conversation,
          do: socket,
          else: push_patch(socket, to: "/admin/assistant/#{conversation.id}")

      {:noreply,
       socket
       |> assign(conversation: reload(conversation, user), draft: "", progress: gettext("Thinking"))
       |> assign_run(run)
       |> assign_new_messages()
       |> push_event("b:assistant:clear", %{})}
    else
      {:error, message} -> {:noreply, put_toast(socket, :error, message)}
    end
  end

  def handle_event("cancel_run", _, socket) do
    %{conversation: conversation, current_user: user} = socket.assigns

    if conversation do
      Agent.cancel(conversation.id, user)
      {:noreply, assign_run(socket, Agent.latest_run(conversation.id, user))}
    else
      {:noreply, assign(socket, :progress, nil)}
    end
  end

  def handle_event("toggle_history", _, socket),
    do: {:noreply, socket |> update(:show_history, &(!&1)) |> assign_conversations()}

  def handle_event("apply", %{"id" => id, "version" => version}, socket) do
    user = socket.assigns.current_user
    version = String.to_integer(version)
    socket = assign(socket, applying: true, error: nil)

    # The click is the approval: it approves exactly the version on screen,
    # then applies that version.
    with {:ok, _} <- approve(id, version, user),
         {:ok, receipt} <-
           Proposals.apply(id, version, user, publish: publishing(socket.assigns)) do
      {:noreply,
       socket
       |> assign(applying: false, receipt: receipt)
       |> discard_previews()
       |> assign(:preview, nil)
       |> assign_proposal()
       |> assign_connected()
       |> put_toast(:info, gettext("Changes applied"))}
    else
      {:error, message} -> {:noreply, socket |> assign(applying: false, error: message) |> assign_proposal()}
    end
  end

  def handle_event("leave_out", %{"operations" => indices, "subject" => subject}, socket) do
    %{proposal: proposal, conversation: conversation, current_user: user} = socket.assigns
    indices = indices |> String.split(",", trim: true) |> Enum.map(&String.to_integer/1)

    case Proposals.leave_out(proposal.id, proposal.version, indices, user) do
      # A proposal from a connected tool has no conversation to note it in.
      {:ok, refined} when is_nil(conversation) ->
        {:noreply,
         socket
         |> discard_previews()
         |> assign(:preview, nil)
         |> push_patch(to: "/admin/assistant/connected/#{refined.id}")}

      {:ok, refined} ->
        conversation |> Ecto.Changeset.change(proposal_id: refined.id) |> Brando.Repo.update!()
        Agent.note(conversation.id, gettext("Left out of the proposal: %{change}", change: subject), user)

        {:noreply,
         socket
         |> assign(:conversation, reload(conversation, user))
         |> discard_previews()
         |> assign(:preview, nil)
         |> assign_proposal()
         |> assign_messages()}

      {:error, message} ->
        {:noreply, put_toast(socket, :error, message)}
    end
  end

  def handle_event("toggle_publish", %{"key" => key}, socket) do
    publish = socket.assigns.publish
    publish = if MapSet.member?(publish, key), do: MapSet.delete(publish, key), else: MapSet.put(publish, key)
    {:noreply, assign(socket, :publish, publish)}
  end

  def handle_event("undo", _, socket) do
    %{proposal: proposal, current_user: user} = socket.assigns

    case Proposals.undo(proposal.id, user) do
      {:ok, _receipt} ->
        {:noreply,
         socket |> assign_proposal() |> assign_connected() |> put_toast(:info, gettext("The proposal is undone"))}

      {:error, message} ->
        {:noreply, assign(socket, :error, message)}
    end
  end

  # With several entries, the editor first chooses which ones the link shows.
  def handle_event("share_review", %{"keys" => keys}, socket) when is_list(keys) and keys != [] do
    all = Enum.map(socket.assigns.review, & &1.key)
    keys = Enum.filter(all, &(&1 in keys))
    token = Proposals.share_token(socket.assigns.proposal, if(keys == all, do: nil, else: keys))

    {:noreply,
     assign(socket, share_choice: nil, review_link: Brando.endpoint().url() <> "/admin/assistant/shared/" <> token)}
  end

  def handle_event("share_review", %{"keys" => _}, socket), do: {:noreply, socket}

  def handle_event("share_review", _, socket) do
    case socket.assigns.review do
      [_, _ | _] = review ->
        {:noreply, assign(socket, :share_choice, Enum.map(review, & &1.key))}

      # Only image files replaced: no entry to choose, the whole proposal
      [] ->
        token = Proposals.share_token(socket.assigns.proposal)
        {:noreply, assign(socket, review_link: Brando.endpoint().url() <> "/admin/assistant/shared/" <> token)}

      review ->
        handle_event("share_review", %{"keys" => Enum.map(review, & &1.key)}, socket)
    end
  end

  def handle_event("cancel_share", _, socket), do: {:noreply, assign(socket, :share_choice, nil)}

  # A click sent before the last patch reached the browser can arrive after
  # the preview closed or the proposal went (refused at review, or another
  # conversation opened).
  def handle_event("share_page", _, %{assigns: %{proposal: proposal, preview: %{}}} = socket)
      when not is_nil(proposal) do
    %{preview: preview, current_user: user} = socket.assigns

    with true <- page_shareable?(proposal) and is_nil(socket.assigns.stale),
         {target, _} <- Enum.find(proposal.targets, fn {target, _} -> Proposals.Proposal.key(target) == preview.key end),
         {:ok, url, days} <-
           Proposals.Preview.share(proposal, target, user,
             preview_target: preview.target,
             shared: !!socket.assigns.shared
           ) do
      {:noreply, assign(socket, :share_url, %{url: url, days: days})}
    else
      false ->
        {:noreply, socket}

      # The proposal changed before its event could render the preview again.
      nil ->
        {:noreply, socket |> discard_previews() |> assign(:preview, nil)}

      {:error, :forbidden} ->
        {:noreply, put_toast(socket, :error, gettext("You do not have permission to share pages."))}

      {:error, :problems} ->
        {:noreply,
         put_toast(
           socket,
           :error,
           gettext("A proposal with problems cannot be shared. Leave out the changes with problems first.")
         )}

      # A proposal discarded or refined in another tab shows as it is now.
      # Each render reloads the frame, so only a new proposal renders it.
      {:error, reason} ->
        shown = proposal_version(proposal)

        socket =
          if socket.assigns.shared,
            do: socket,
            else: socket |> refresh_conversation() |> assign_proposal()

        case proposal_version(socket.assigns.proposal) do
          ^shown ->
            {:noreply, put_toast(socket, :error, share_refusal(reason))}

          nil ->
            {:noreply, socket |> render_open_preview() |> put_toast(:error, share_refusal(reason))}

          _refined ->
            message = gettext("The proposal has changed: review the new version before sharing.")
            {:noreply, socket |> render_open_preview() |> put_toast(:error, message)}
        end
    end
  end

  def handle_event("share_page", _, socket), do: {:noreply, socket |> discard_previews() |> assign(:preview, nil)}

  # The proposal on screen, or one that can no longer be loaded for review.
  # The click names the one it was made on: if the review has changed to
  # another proposal since, nothing is discarded.
  def handle_event("cancel_proposal", params, socket) do
    id = params["id"]

    # A discarded proposal's earlier apply or undo error is no longer current.
    socket =
      if id && id == shown_proposal_id(socket.assigns) && Proposals.cancel(id, socket.assigns.current_user) == :ok,
        do: assign(socket, :error, nil),
        else: socket

    {:noreply, socket |> assign_proposal() |> assign_connected()}
  end

  # Where the preview has an address, it opens there. From the card, the
  # browser's back button closes it again; from one entry to another, the
  # address is replaced.
  def handle_event("preview", %{"key" => key}, socket) do
    if preview_param?(socket),
      do: {:noreply, push_patch(socket, to: review_path(socket, key), replace: not is_nil(socket.assigns.preview))},
      else: {:noreply, open_preview(socket, key)}
  end

  # A draft has no public page: its card opens the saved entry's preview in
  # a new tab, as the entry form's standalone preview does.
  def handle_event("preview_saved", %{"key" => key}, socket) do
    with %{} = entry <- Enum.find(socket.assigns.review, &(&1.key == key)),
         {schema, id} when is_integer(id) <- entry[:saved_target] || entry.target,
         {:ok, cache_key} <- Proposals.Preview.render_saved(schema, id, socket.assigns.current_user) do
      {:noreply, push_event(socket, "b:open_window", %{url: "/__livepreview?key=#{cache_key}&mode=standalone"})}
    else
      {:error, message} when is_binary(message) ->
        {:noreply, put_toast(socket, :error, gettext("The page could not be rendered: %{message}", message: message))}

      _ ->
        {:noreply, put_toast(socket, :error, gettext("This page cannot be previewed."))}
    end
  end

  def handle_event("preview_version", %{"version" => version}, socket) when version in ~w(before proposed),
    do: {:noreply, render_preview(socket, %{socket.assigns.preview | version: version})}

  def handle_event("preview_target", %{"target" => target}, socket),
    do: {:noreply, render_preview(socket, %{socket.assigns.preview | target: target})}

  def handle_event("preview_viewport", %{"viewport" => viewport}, socket) when viewport in ~w(desktop mobile),
    do: {:noreply, update(socket, :preview, &%{&1 | viewport: viewport})}

  def handle_event("toggle_highlight", _, socket), do: {:noreply, update(socket, :preview, &%{&1 | show: !&1.show})}

  def handle_event("close_preview", _, socket) do
    if preview_param?(socket),
      do: {:noreply, push_patch(socket, to: review_path(socket, nil))},
      else: {:noreply, close_preview(socket)}
  end

  # The pickers browse the whole library; choosing an item attaches it, and
  # choosing it again detaches it.
  def handle_event("browse_library", %{"kind" => kind}, socket) when kind in ~w(image video) do
    ids = attached_ids(socket.assigns.conversation, kind)

    case kind do
      "image" ->
        send_update(ImagePicker,
          id: "image-picker",
          config_target: :all,
          event_target: nil,
          multi: true,
          selected_images: ids
        )

      "video" ->
        send_update(VideoPicker,
          id: "video-picker",
          config_target: :all,
          event_target: nil,
          multi: true,
          selected_videos: ids
        )
    end

    {:noreply, socket}
  end

  def handle_event("select_image", %{"id" => id}, socket), do: toggle_attachment(socket, "image", id)
  def handle_event("select_video", %{"id" => id}, socket), do: toggle_attachment(socket, "video", id)

  def handle_event("detach", %{"alias" => alias}, socket) do
    if conversation = socket.assigns.conversation,
      do: Agent.detach(conversation.id, alias, socket.assigns.current_user)

    {:noreply, refresh_conversation(socket)}
  end

  ## Agent and upload events

  # Events of the conversation on screen only: one still queued from the
  # conversation the editor just left must not change this one.
  def handle_info({:agent, id, event}, socket) do
    case socket.assigns.conversation do
      %{id: ^id} -> agent_event(event, socket)
      _ -> {:noreply, socket}
    end
  end

  # A run's process may be on a node that cannot message this page (the other
  # colour of a blue/green deploy). While it holds the conversation, the page
  # reads the run again now and then; a run whose node went away is let go.
  def handle_info(:check_run, socket) do
    socket = assign(socket, :run_check, nil)

    case socket.assigns.conversation do
      %{id: id} ->
        busy? = running?(socket.assigns.run)
        socket = assign_run(socket, Agent.latest_run(id, socket.assigns.current_user))

        if busy? and not running?(socket.assigns.run),
          do: {:noreply, finished_run(socket)},
          else: {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info({:assets_reserved, %{"kind" => "ai_conversation"}, uploads}, socket) do
    with {:ok, conversation} <- ensure_conversation(socket),
         {:ok, _} <- Agent.reserve(conversation.id, uploads, socket.assigns.current_user) do
      socket =
        if socket.assigns.conversation,
          do: socket,
          else: push_patch(socket, to: "/admin/assistant/#{conversation.id}")

      {:noreply, socket |> assign(:conversation, conversation) |> refresh_conversation()}
    else
      {:error, message} -> {:noreply, put_toast(socket, :error, message)}
    end
  end

  def handle_info({:asset_ready, %{"kind" => "ai_conversation", "upload_ref" => ref}, asset}, socket) do
    if conversation = socket.assigns.conversation do
      case Agent.fulfil(conversation.id, ref, asset, socket.assigns.current_user) do
        {:ok, _} -> {:noreply, refresh_conversation(socket)}
        {:error, message} -> {:noreply, put_toast(socket, :error, message)}
      end
    else
      {:noreply, socket}
    end
  end

  # A connected tool stored or cancelled a proposal, or the person applied,
  # undid, discarded or narrowed one, here or in another tab. The event says
  # only that something changed: what the page shows is read again as it is
  # read when the page opens.
  def handle_info({Proposals, :changed, _id}, socket), do: {:noreply, refresh_connected(socket)}

  def handle_info({__MODULE__, :expiry}, socket),
    do: {:noreply, socket |> assign(:expiry_timer, nil) |> refresh_connected()}

  def handle_info(_message, socket), do: {:noreply, socket}

  # A stopping run's last steps do not take "Stopping…" away.
  defp agent_event({:progress, text}, socket) do
    if stopping?(socket.assigns.run) and text,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :progress, text)}
  end

  defp agent_event({:message, _}, socket), do: {:noreply, assign_new_messages(socket)}

  defp agent_event({:proposal, _}, socket),
    do: {:noreply, socket |> refresh_conversation() |> assign_proposal() |> render_open_preview()}

  defp agent_event({:attachments, _}, socket), do: {:noreply, refresh_conversation(socket)}
  # Events from different processes may arrive out of order: a stale
  # "stopping" after "cancelled", or an earlier run's end after the next began.
  # The run is read again, so the page shows where it really is.
  defp agent_event({:run, _run}, socket),
    do: {:noreply, assign_run(socket, Agent.latest_run(socket.assigns.conversation.id, socket.assigns.current_user))}

  defp agent_event(_event, socket), do: {:noreply, socket}

  # Each render reloads the frame and resets its scroll: as the proposal
  # event, only a new proposal renders the open preview again.
  defp finished_run(socket) do
    shown = proposal_version(socket.assigns.proposal)
    socket = socket |> refresh_conversation() |> assign_messages() |> assign_proposal()

    if proposal_version(socket.assigns.proposal) == shown, do: socket, else: render_open_preview(socket)
  end

  defp proposal_version(nil), do: nil
  defp proposal_version(proposal), do: {proposal.id, proposal.version}

  defp connected_review(socket, id, params) do
    if connected?(socket) && socket.assigns.conversation,
      do: Phoenix.PubSub.unsubscribe(Brando.pubsub(), topic(socket.assigns.conversation.id))

    socket =
      socket
      |> discard_previews()
      |> assign(
        conversation: nil,
        target: nil,
        guidance: [],
        messages: [],
        turns: [],
        cost: nil,
        run: nil,
        progress: nil,
        receipt: nil,
        error: nil,
        preview: nil,
        publish: MapSet.new(),
        review_link: nil,
        share_choice: nil,
        share_url: nil,
        proposal_id: id
      )
      # The proposal first: its deadline is timed with the list's
      |> assign_proposal()
      |> assign_connected()

    case socket.assigns.proposal do
      # A conversation's proposal is reviewed in its conversation.
      %{conversation_id: id} when is_binary(id) -> {:noreply, push_patch(socket, to: "/admin/assistant/#{id}")}
      _ -> {:noreply, preview_param(socket, params)}
    end
  end

  defp shared_review(socket, token, params) do
    user = socket.assigns.current_user

    with {:ok, {id, version, keys}} <- Proposals.verify_share_token(token),
         {:ok, proposal} <- Proposals.get_shared(id, version, user) do
      owner = Brando.Repo.get(Brando.Users.User, proposal.actor_id)

      {:noreply,
       socket
       |> assign(
         # A link made for some entries shows, and previews, only those.
         shared: %{by: owner && owner.name, token: token, keys: keys},
         proposal: proposal,
         review: proposal |> Review.entries() |> Enum.filter(&(is_nil(keys) or &1.key in keys)),
         # A link made for some entries leaves the image files out
         replacements: if(is_nil(keys), do: ImageReplacement.review(proposal), else: []),
         receipt: nil,
         error: nil,
         preview: nil
       )
       |> assign_media()
       |> preview_param(params)}
    else
      _ ->
        {:noreply,
         socket
         |> put_toast(:error, gettext("This review link has expired or the proposal is no longer available."))
         |> push_navigate(to: "/admin/assistant")}
    end
  end

  ## Page preview

  # A proposal from connected tools and a shared one open on a page preview
  # with `?preview=<entry key>`, or a bare `?preview` for the first entry with
  # a page preview, so a link can lead straight to the page. Closing the
  # preview patches it away, so back and forward work. A conversation's
  # preview has no address.
  defp preview_param?(%{assigns: %{live_action: action}}), do: action in [:connected, :shared]

  # A patch of the proposal on screen that only opens, switches or closes its
  # preview: the review stays as it is.
  defp preview_patch?(socket, params), do: Map.has_key?(params, "preview") or not is_nil(socket.assigns.preview)

  defp preview_param(socket, %{"preview" => key}) do
    case previewable_key(socket.assigns, key) do
      nil -> close_preview(socket)
      key -> open_preview(socket, key)
    end
  end

  defp preview_param(socket, _params), do: close_preview(socket)

  # What the review offers to preview: under review, the first entry with a
  # page preview from its card, and any entry the preview's tabs list.
  defp previewable_key(%{proposal: %{}} = assigns, key) do
    if under_review?(assigns) do
      entries = Enum.reject(assigns.review, &(&1.action == :source))
      entry = if key == "", do: Enum.find(entries, & &1.preview?), else: Enum.find(entries, &(&1.key == key))
      entry && entry.key
    end
  end

  defp previewable_key(_assigns, _key), do: nil

  defp review_path(%{assigns: %{live_action: :shared, shared: %{token: token}}}, key),
    do: with_preview("/admin/assistant/shared/#{token}", key)

  defp review_path(%{assigns: %{proposal: %{id: id}}}, key), do: with_preview("/admin/assistant/connected/#{id}", key)
  defp review_path(_socket, _key), do: "/admin/assistant/connected"

  defp with_preview(path, nil), do: path
  defp with_preview(path, key), do: Review.preview_path(path, key)

  # Opens the page preview of entry `key` with the view chosen so far; the
  # first opens the proposed version on the desktop. The first render has
  # no frame: the connected page renders it, once.
  defp open_preview(socket, key) do
    preview = socket.assigns.preview || %{version: "proposed", viewport: "desktop", show: true, target: nil}
    # A named view belongs to one content type; another entry starts on its default.
    preview = if preview[:key] == key, do: preview, else: %{preview | target: nil}
    socket = if socket.assigns.preview, do: socket, else: push_event(socket, "b:assistant:review_top", %{})
    preview = Map.put(preview, :key, key)

    if connected?(socket),
      do: render_preview(socket, preview),
      else: assign(socket, :preview, Map.put(preview, :frame, :pending))
  end

  defp close_preview(socket), do: socket |> discard_previews() |> assign(:preview, nil)

  defp under_review?(assigns),
    do: is_nil(assigns.receipt) and assigns.proposal.status in ~w(pending approved) and is_nil(assigns[:stale])

  # Renders the chosen entry of the proposal on screen through the site's own
  # preview target. Only the latest frame's cache key is kept.
  defp render_preview(%{assigns: %{proposal: nil}} = socket, _preview), do: assign(socket, :preview, nil)

  defp render_preview(%{assigns: %{shared: %{keys: [_ | _] = keys}}} = socket, preview) do
    if preview.key in keys, do: preview!(socket, preview), else: assign(socket, :preview, nil)
  end

  defp render_preview(socket, preview), do: preview!(socket, preview)

  defp render_open_preview(socket),
    do: if(preview = socket.assigns.preview, do: render_preview(socket, preview), else: socket)

  defp preview!(socket, preview) do
    socket = discard_previews(socket)

    case Enum.find(socket.assigns.proposal.targets, fn {target, _} -> Proposals.Proposal.key(target) == preview.key end) do
      nil ->
        assign(socket, :preview, nil)

      {target, _} ->
        version = String.to_existing_atom(preview.version)

        frame =
          case Proposals.Preview.render(socket.assigns.proposal, target, socket.assigns.current_user,
                 version: version,
                 preview_target: preview.target,
                 shared: !!socket.assigns.shared
               ) do
            {:ok, %{key: key}} -> {:ok, key}
            {:error, reason} when reason in [:not_created, :no_preview_target, :problems] -> reason
            {:error, message} -> {:error, to_string(message)}
          end

        keys =
          case frame do
            {:ok, key} -> [key]
            _ -> []
          end

        assign(socket, preview: Map.put(preview, :frame, frame), preview_keys: keys)
    end
  end

  # A page link shows the frame it was made from, so it goes with the frame.
  defp discard_previews(socket) do
    Proposals.Preview.discard(socket.assigns.preview_keys)
    assign(socket, preview_keys: [], share_url: nil)
  end

  # The preview, the links and the entries to publish belong to the proposal
  # of the conversation the page leaves.
  defp leave_review(socket) do
    socket
    |> discard_previews()
    |> assign(preview: nil, publish: MapSet.new(), review_link: nil, share_choice: nil)
  end

  # Why a page link was not made, in the editor's words. A proposal's own
  # reasons come as translated messages; the site's asset and storage reasons
  # (atoms, tuples, a changeset) are logged and named by what failed.
  defp share_refusal(message) when is_binary(message), do: message

  defp share_refusal(:no_preview_target),
    do: gettext("Page preview is not configured for this content type. Review the changes in the entry card.")

  # As the entry form's share: the release has no build to pin
  defp share_refusal(:no_frontend_assets),
    do:
      gettext(
        "The site has no frontend build to share this preview with, so no link was created. Build it into priv/static with pnpm build in assets/frontend, then try again."
      )

  # As the entry form's share: the development site has no set to pin
  defp share_refusal(:dev_site_without_set),
    do:
      gettext(
        "This site loads its frontend from the Vite dev server, which a shared link cannot use, and it has no uploaded asset set, so no link was created. Build the site's frontend and upload the build as its asset set, then try again."
      )

  # As the entry form's share: anything but a missing site or a stored
  # preview's failed insert is the site's assets failing to be captured.
  defp share_refusal(reason) do
    Logger.error("Sharing an assistant page failed: #{inspect(reason)}")

    if reason == :missing_site_context or is_struct(reason, Ecto.Changeset),
      do: gettext("The link could not be created. Check the server log and try again."),
      else:
        gettext(
          "The frontend assets for this preview could not be captured, so no link was created. Check the server log and try again."
        )
  end

  attr :stale, :map, required: true

  # Why the proposal that was on screen can no longer be acted on, with the
  # way to its newer version when it was replaced
  defp stale_notice(assigns) do
    ~H"""
    <div
      class="assistant-feedback is-warning assistant-stale"
      role="status"
      id="assistant-stale"
      data-reason={@stale.reason}
    >
      <p>{stale_label(@stale.reason)}</p>
      <.link :if={@stale[:newest]} patch={"/admin/assistant/connected/#{@stale.newest}"} class="btn">
        {gettext("Show it")}
      </.link>
    </div>
    """
  end

  # A page link is made for a proposal a review link could still show.
  defp page_shareable?(nil), do: false
  defp page_shareable?(proposal), do: proposal.status in ~w(pending approved applied)

  # Past its deadline a proposal under review can no longer be acted on, and
  # the server refuses what is sent for it.
  defp expired?(%{status: status, expires_at: %DateTime{} = at}) when status in ~w(pending approved),
    do: DateTime.compare(at, DateTime.utc_now()) != :gt

  defp expired?(_proposal), do: false

  def terminate(_reason, socket) do
    Proposals.Preview.discard(socket.assigns[:preview_keys] || [])
    :ok
  end

  # A card leads with media only when it places new content: a new entry or
  # new blocks. For other changes the media belong to one change among many.
  defp adds_content?(entry), do: Enum.all?(entry.changes, &(&1.type in [:create, :insert_block, :fields]))

  # What a change is about, for the note left in the conversation.
  defp change_subject(%{type: :fields}), do: gettext("the entry's fields")
  defp change_subject(%{block: block}) when is_binary(block), do: block
  defp change_subject(%{module: module}) when is_binary(module), do: gettext("a new %{module} block", module: module)
  defp change_subject(_change), do: gettext("a change")

  # Media titles may be translated: the admin's language, English, or any.
  defp plain(%{} = text),
    do: text[Gettext.get_locale(Brando.Gettext)] || text["en"] || text |> Map.values() |> List.first()

  defp plain(text), do: text

  defp receipt_badge(item, receipt) do
    cond do
      item.key in (receipt.mappings["published"] || []) -> gettext("Published")
      item.action == :create -> gettext("Created as draft")
      item.action == :source -> gettext("Unchanged")
      true -> gettext("Updated")
    end
  end

  defp action_label(:create), do: gettext("Create")
  # Blocks are copied from it; it is not changed.
  defp action_label(:source), do: gettext("Source")
  defp action_label(_action), do: gettext("Update")

  defp action_tone(action) when action in [:create, :update], do: "badge--ai"
  defp action_tone(_action), do: nil

  # New entries and drafts can be published as the proposal is applied. A new
  # translation stays unpublished: its texts are still to translate.
  defp publishable?(%{translation?: true}), do: false
  defp publishable?(entry), do: entry.action == :create or (entry.action == :update and entry.status == "draft")

  # Entries still holding placeholders stay drafts, whatever was ticked.
  defp publishing(%{publish: publish, review: review}) do
    unfinished = for %{placeholders: [_ | _], key: key} <- review || [], do: key
    publish |> MapSet.to_list() |> Enum.reject(&(&1 in unfinished))
  end

  defp language_state(:changed), do: gettext("changed in this proposal too")
  defp language_state(:follows), do: gettext("follows when applied, with text to translate")
  defp language_state(:unchanged), do: gettext("not changed")

  defp thumb_icon(kind) do
    case to_string(kind) do
      "video" -> "film"
      "file" -> "file"
      _ -> "image"
    end
  end

  defp frame_url(nil), do: nil
  defp frame_url(%{url: "/" <> _ = path}), do: String.replace(Brando.Utils.hostname(path), ~r{^https?://}, "")
  defp frame_url(%{url: url}) when is_binary(url), do: String.replace(url, ~r{^https?://}, "")
  defp frame_url(%{title: title}), do: gettext("%{title} (no address yet)", title: title)

  defp default_target(%{preview_targets: targets}) do
    if Enum.any?(targets, &(elem(&1, 0) == "default")), do: "default", else: targets |> List.first({nil, nil}) |> elem(0)
  end

  defp tab_summary(%{action: :create}), do: gettext("New entry")

  defp tab_summary(entry) do
    blocks = Enum.count(entry.changes, &(&1.type == :insert_block))

    if blocks > 0,
      do: ngettext("%{count} block added", "%{count} blocks added", blocks),
      else: ngettext("%{count} change", "%{count} changes", length(entry.changes))
  end

  ## Data

  defp ensure_conversation(%{assigns: %{conversation: %{} = conversation}}), do: {:ok, conversation}

  defp ensure_conversation(socket) do
    user = socket.assigns.current_user

    opts =
      if target = socket.assigns.target,
        do: [target: Map.take(target, ~w(content_type id field))],
        else: [language: socket.assigns[:content_language]]

    with {:ok, conversation} <- Agent.start_conversation(user, opts) do
      if connected?(socket), do: Agent.subscribe(conversation.id)
      {:ok, conversation}
    end
  end

  defp reload(conversation, user) do
    case Agent.get_conversation(conversation.id, user) do
      {:ok, conversation} -> conversation
      _ -> conversation
    end
  end

  defp refresh_conversation(%{assigns: %{conversation: nil}} = socket), do: socket

  defp refresh_conversation(socket) do
    socket
    |> assign(:conversation, reload(socket.assigns.conversation, socket.assigns.current_user))
    |> assign_media()
  end

  # The guidance the assistant follows here: for the conversation, or for the
  # entry a new conversation will be opened for.
  defp assign_guidance(socket) do
    conversation =
      socket.assigns.conversation ||
        %Agent.Conversation{scope: Brando.Content.Transfer.scope(), target: socket.assigns.target}

    assign(socket, :guidance, Agent.Guidance.for_conversation(conversation))
  end

  defp assign_conversations(socket),
    do: assign(socket, :conversations, Agent.list_conversations(socket.assigns.current_user))

  defp assign_messages(%{assigns: %{conversation: nil}} = socket),
    do: assign(socket, messages: [], turns: [], cost: nil)

  # The turns are built once per update: step labels read the stored tool
  # results. The cost follows each model call, which each new message marks.
  defp assign_messages(socket) do
    %{conversation: conversation, current_user: user} = socket.assigns
    messages = Agent.messages(conversation.id, user)
    cost = if Agent.config()[:show_cost], do: Agent.cost(conversation.id, user)
    socket |> assign(messages: messages, turns: turns(messages), cost: cost) |> assign_media()
  end

  # Messages are read whole, so the page can show a run's later messages
  # before their events arrive, the run's `{:proposal, id}` among them. The
  # run points the conversation at its proposal before it writes the tool
  # result, so a tool result not shown before brings the proposal with it.
  # An open preview waits for that event: each render reloads its frame.
  defp assign_new_messages(socket) do
    shown = tool_results(socket.assigns.messages)
    socket = assign_messages(socket)

    if tool_results(socket.assigns.messages) == shown,
      do: socket,
      else: socket |> refresh_conversation() |> assign_proposal()
  end

  defp tool_results(messages), do: for(%{role: "tool", id: id} <- messages, do: id)

  # An error belongs to the proposal it was shown with: a failed apply keeps
  # it over the same proposal reloaded, another proposal starts without it.
  # A page link made before the proposal was discarded or undone goes with it.
  defp assign_proposal(socket) do
    socket =
      case proposal_id(socket.assigns) do
        nil ->
          socket
          |> assign(proposal: nil, unloadable_id: nil, review: [], replacements: [], error: nil)
          |> assign_media()

        id ->
          assign_proposal(socket, id)
      end

    socket = if page_shareable?(socket.assigns.proposal), do: socket, else: assign(socket, :share_url, nil)

    # Read now, so it is current until something changes it
    if socket.assigns.live_action == :connected,
      do: socket |> assign(:stale, nil) |> check_stale(),
      else: assign(socket, :stale, nil)
  end

  defp assign_proposal(socket, id) do
    user = socket.assigns.current_user
    socket = if id == shown_proposal_id(socket.assigns), do: socket, else: assign(socket, :error, nil)

    case Proposals.get(id, user) do
      {:ok, proposal} ->
        receipt = if proposal.status == "applied", do: Proposals.receipt(proposal.id, user)
        review = proposal |> Review.entries() |> with_saved_urls(receipt)

        socket
        |> assign(
          proposal: proposal,
          unloadable_id: nil,
          review: review,
          replacements: ImageReplacement.review(proposal),
          receipt: receipt
        )
        |> assign_media()

      # One that can no longer be reviewed or applied, such as one naming a
      # content type outside the catalogue, can still be discarded. One that
      # cannot, such as one just discarded, leaves the empty state, which
      # shows no reason.
      {:error, message} ->
        unloadable_id = if Proposals.discardable?(id, user), do: id

        assign(socket,
          proposal: nil,
          unloadable_id: unloadable_id,
          review: [],
          replacements: [],
          error: unloadable_id && message
        )
    end
  end

  defp shown_proposal_id(%{proposal: %{id: id}}), do: id
  defp shown_proposal_id(%{unloadable_id: id}), do: id

  # The URL's proposal id as the database returns it (lowercase), so it
  # compares with the loaded proposal's; one that is not a UUID is kept, and
  # its lookup refused.
  defp uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> id
    end
  end

  defp uuid(id), do: id

  # The proposal on screen: the one chosen under "From connected tools", or
  # the conversation's.
  defp proposal_id(%{live_action: :connected, proposal_id: id}), do: id
  defp proposal_id(%{conversation: %{proposal_id: id}}) when is_binary(id), do: id
  defp proposal_id(_assigns), do: nil

  defp assign_connected(socket) do
    user = socket.assigns.current_user
    connected = Proposals.list_external(user)

    socket
    |> assign(
      connected: connected,
      # Assigned, so a row re-renders when its deadline passes and nothing else changed
      connected_states: Map.new(connected, &{&1.id, connected_state(&1)}),
      connected_count: Proposals.count_external(user)
    )
    |> assign_connections()
    |> schedule_expiry()
  end

  # The person's connections to this site environment: each proposal links
  # to the live page (`Brando.MCP.Watch`) of the newest connection of its
  # client. Read with the list, so a connection made since is linked too.
  defp assign_connections(socket) do
    site_id = socket.assigns[:current_site] && socket.assigns.current_site.id
    environment_id = socket.assigns[:current_environment] && socket.assigns.current_environment.id

    grants =
      for grant <- MCP.list_user_grants(socket.assigns.current_user),
          grant.site_id == site_id and grant.environment_id == environment_id,
          do: grant

    # Newest first: the first of a client is its newest connection, keyed
    # by the name its proposals store
    connections = grants |> Enum.reverse() |> Map.new(&{Proposals.client_name(&1.client_name), Watch.path(&1)})
    assign(socket, :connections, connections)
  end

  # A proposal expires with time, not with a write: the list, the count and
  # the open proposal are read again when the next one waiting for review
  # expires, listed or not. A timer holds 49 days at most; proposals expire
  # within a day.
  defp schedule_expiry(socket) do
    if socket.assigns.expiry_timer, do: Process.cancel_timer(socket.assigns.expiry_timer)
    now = DateTime.utc_now()

    open =
      case socket.assigns.proposal do
        %{status: status, expires_at: expires_at} when status in ~w(pending approved) -> [expires_at]
        _ -> []
      end

    next =
      [Proposals.next_external_expiry(socket.assigns.current_user) | open]
      |> Enum.filter(&(&1 && DateTime.compare(&1, now) == :gt))
      |> Enum.min(DateTime, fn -> nil end)

    timer =
      if next && connected?(socket),
        do:
          Process.send_after(
            self(),
            {__MODULE__, :expiry},
            min(DateTime.diff(next, now, :millisecond) + 1, :timer.hours(24))
          )

    assign(socket, :expiry_timer, timer)
  end

  # Something changed the person's proposals: the list and the count are
  # read again. The proposal under review is not: what changed it is told
  # beside it, and it stays on screen until the person moves on.
  defp refresh_connected(socket) do
    socket = assign_connected(socket)
    if socket.assigns.live_action == :connected, do: check_stale(socket), else: socket
  end

  # Why the proposal on screen can no longer be acted on, when it changed
  # since it was read: a newer version, applied, discarded, undone or
  # expired. Approve and everything else that acts on it is withdrawn; the
  # server refuses a stale approve anyway.
  defp check_stale(%{assigns: %{proposal: %{id: id, status: shown}}} = socket) do
    stale =
      case Proposals.standing(id, socket.assigns.current_user) do
        {:ok, standing} -> stale(shown, standing)
        :error -> nil
      end

    assign(socket, :stale, stale)
  end

  # One that could not be loaded offers only Discard, until it is discarded
  # or applied elsewhere. A newer version that replaced it is named in its
  # place, as for one that could be read.
  defp check_stale(%{assigns: %{proposal: nil, unloadable_id: id}} = socket) when is_binary(id) do
    user = socket.assigns.current_user

    if Proposals.discardable?(id, user) do
      socket
    else
      stale =
        case Proposals.standing(id, user) do
          {:ok, %{status: "superseded"} = standing} -> stale("pending", standing)
          _ -> nil
        end

      assign(socket, unloadable_id: nil, error: nil, stale: stale)
    end
  end

  defp check_stale(socket), do: socket

  defp stale(_shown, %{status: "superseded", newest: newest}), do: %{reason: :superseded, newest: newest}

  defp stale(shown, %{status: status} = standing) when shown in ~w(pending approved) do
    case status do
      status when status in ~w(pending approved) ->
        if DateTime.compare(standing.expires_at, DateTime.utc_now()) == :gt, do: nil, else: %{reason: :expired}

      "applied" ->
        %{reason: :applied}

      "undone" ->
        %{reason: :undone}

      "cancelled" ->
        %{reason: :cancelled}
    end
  end

  defp stale("applied", %{status: "undone"}), do: %{reason: :undone}
  defp stale(_shown, _standing), do: nil

  # After apply, link each card to the entry it produced, including new ones.
  defp with_saved_urls(review, nil), do: review

  defp with_saved_urls(review, receipt) do
    Enum.map(review, fn entry ->
      case receipt.after[entry.key] do
        %{"schema" => schema, "id" => id} ->
          entry
          |> Map.put(:saved_url, saved_url(schema, id))
          |> with_created_address(schema, id)

        _ ->
          entry
      end
    end)
  end

  # A new entry has an address once it is saved.
  defp with_created_address(%{action: :create} = entry, schema, id) do
    case Brando.Content.Proposals.Codec.schema(schema) do
      {:ok, module} -> Map.merge(entry, %{saved_target: {module, id}, address: Review.address(module, id)})
      :error -> entry
    end
  end

  defp with_created_address(entry, _schema, _id), do: entry

  defp saved_url(schema, id) do
    case Brando.Content.Proposals.Codec.schema(schema) do
      {:ok, module} -> admin_url(module, id)
      :error -> nil
    end
  end

  defp admin_url(schema, id) do
    schema.__admin_route__(:update, [id])
  rescue
    _ -> nil
  end

  # Thumbnails for attachments and for media placed by the proposal, loaded
  # in one query per kind.
  defp assign_media(socket) do
    attachments = (socket.assigns.conversation && socket.assigns.conversation.attachments) || []

    suggested =
      for %{role: "request", kind: kind, suggested: ids} <- socket.assigns[:turns] || [],
          id <- ids,
          do: {to_kind(kind), id}

    refs =
      Enum.flat_map(attachments, &if(&1["id"], do: [{to_kind(&1["kind"]), &1["id"]}], else: [])) ++
        Review.media(socket.assigns.review) ++ suggested

    assign(socket, :media, load_media(Enum.uniq(refs)))
  end

  defp load_media(refs) do
    image_ids = for {:image, id} <- refs, do: id
    video_ids = for {:video, id} <- refs, do: id
    file_ids = for {:file, id} <- refs, do: id

    images =
      if image_ids == [],
        do: [],
        else: Repo.all(from(i in Brando.Images.Image, where: i.id in ^image_ids))

    videos =
      if video_ids == [],
        do: [],
        else: Repo.all(from(v in Brando.Videos.Video, where: v.id in ^video_ids, preload: [:thumbnail]))

    files =
      if file_ids == [],
        do: [],
        else: Repo.all(from(f in Brando.Files.File, where: f.id in ^file_ids))

    Map.new(
      Enum.map(images, &{{:image, &1.id}, %{url: image_url(&1), cover: cover(&1), label: plain(&1.title)}}) ++
        Enum.map(videos, &{{:video, &1.id}, %{url: video_url(&1), cover: cover(&1.thumbnail), label: plain(&1.title)}}) ++
        Enum.map(files, &{{:file, &1.id}, %{url: nil, label: plain(&1.title) || &1.filename}})
    )
  end

  defp attach(socket, kind, id) do
    user = socket.assigns.current_user

    with {:ok, conversation} <- ensure_conversation(socket),
         {:ok, _alias} <- Agent.attach(conversation.id, {String.to_existing_atom(kind), id}, user) do
      socket =
        if socket.assigns.conversation,
          do: socket,
          else: push_patch(socket, to: "/admin/assistant/#{conversation.id}")

      socket |> assign(:conversation, reload(conversation, user)) |> assign_media()
    else
      {:error, message} -> put_toast(socket, :error, message)
    end
  end

  defp toggle_attachment(socket, kind, id) do
    id = if is_integer(id), do: id, else: String.to_integer(id)
    conversation = socket.assigns.conversation

    socket =
      case conversation && Enum.find(conversation.attachments, &(&1["kind"] == kind and &1["id"] == id)) do
        %{"alias" => alias} ->
          Agent.detach(conversation.id, alias, socket.assigns.current_user)
          refresh_conversation(socket)

        _ ->
          attach(socket, kind, id)
      end

    ids = attached_ids(socket.assigns.conversation, kind)

    case kind do
      "image" -> send_update(ImagePicker, id: "image-picker", selected_images: ids)
      "video" -> send_update(VideoPicker, id: "video-picker", selected_videos: ids)
    end

    {:noreply, socket}
  end

  defp attached_ids(nil, _kind), do: []

  defp attached_ids(conversation, kind),
    do: for(%{"kind" => ^kind, "id" => id} <- conversation.attachments || [], do: id)

  # The model's reply is Markdown. It is not trusted like an editor's text, so
  # raw HTML is left out, and an image is a link: content the model read could
  # ask for an image whose address carries the conversation, which the browser
  # would fetch unasked.
  defp markdown(nil), do: ""

  defp markdown(text),
    do: text |> Brando.Markdown.to_html!(breaks: true, safe: true, images: :links) |> Phoenix.HTML.raw()

  # A fresh upload has no sizes until processing finishes; show the original.
  defp image_url(image) do
    size = if Map.has_key?(image.sizes || %{}, "thumb"), do: :thumb, else: :original
    Brando.Utils.img_url(image, size, prefix: Brando.Utils.media_url())
  rescue
    _ -> nil
  end

  defp video_url(%{thumbnail: %Brando.Images.Image{} = thumbnail}), do: image_url(thumbnail)
  defp video_url(_), do: nil

  # A card's cover is shown about 700 CSS px wide, so the 400 px square thumb
  # is too small and crops away the framing. It takes the sizes the image
  # has, cropped to the card around its focal point. Without an uncropped
  # size it falls back as the small thumbs do: the thumb, or the original
  # while the image has no sizes yet.
  defp cover(%Brando.Images.Image{} = image) do
    candidates = Sources.candidates(image, uncropped: true)

    %{
      src: Sources.src(candidates, 720) || image_url(image),
      srcset: Sources.srcset(candidates),
      style: BrandoAdmin.Components.Image.object_position(image)
    }
  rescue
    _ -> nil
  end

  defp cover(_), do: nil

  ## Helpers

  # Tool calls and their results collapse into one list of steps between the
  # user's message and the assistant's answer.
  # Results that make a step's label specific: what was read, which version.
  @labelled_results ~w(entry_outline prepare_proposal attach_folder request_media look_at_media)

  defp turns(messages) do
    results =
      for %{role: "tool", tool_name: name, tool_call_id: id, content: content} <- messages,
          name in @labelled_results,
          {:ok, %{} = result} <- [Jason.decode(content || "")],
          into: %{},
          do: {id, result}

    messages
    |> Enum.reduce([], fn
      %{role: "tool"}, acc ->
        acc

      %{role: "assistant", tool_calls: [_ | _] = calls} = message, acc ->
        {requests, calls} = Enum.split_with(calls, &(&1["name"] == "request_media"))
        steps = Enum.map(calls, &%{id: "#{message.id}-#{&1["id"]}", parts: step_label(&1, results[&1["id"]] || %{})})

        acc =
          if message.content in [nil, ""],
            do: acc,
            else: [%{id: message.id, role: "assistant", content: message.content} | acc]

        acc =
          case {steps, acc} do
            {[], acc} -> acc
            {steps, [%{role: "steps", steps: previous} | rest]} -> [%{role: "steps", steps: previous ++ steps} | rest]
            {steps, acc} -> [%{role: "steps", steps: steps} | acc]
          end

        Enum.reduce(requests, acc, &[media_request(&1, results[&1["id"]] || %{}) | &2])

      message, acc ->
        [%{id: message.id, role: message.role, content: message.content} | acc]
    end)
    |> Enum.reverse()
    |> mark_open_request()
  end

  @library_ids 1..0x7FFFFFFFFFFFFFFF

  # The assistant's request for media, with the library suggestions it was
  # made with.
  defp media_request(%{"arguments" => arguments}, result) do
    args =
      case Jason.decode(arguments || "{}") do
        {:ok, %{} = args} -> args
        _ -> %{}
      end

    %{
      role: "request",
      kind: if(args["kind"] == "video", do: "video", else: "image"),
      reason: if(is_binary(args["reason"]), do: args["reason"]),
      count: if(is_integer(args["count"]), do: args["count"]),
      suggested: suggested_ids(result["suggested"]),
      open?: false
    }
  end

  # Stored from the model's turn, and each is looked up as a library id.
  defp suggested_ids(ids) when is_list(ids), do: Enum.filter(ids, &(&1 in @library_ids))
  defp suggested_ids(_ids), do: []

  defp step_label(%{"name" => name, "arguments" => arguments}, result) do
    args =
      case Jason.decode(arguments || "{}") do
        {:ok, %{} = args} -> args
        _ -> %{}
      end

    ToolSteps.label(name, args, result, failed: !!result["error"])
  end

  # Only the latest request, with no message from the editor after it, can be
  # answered from its card.
  defp mark_open_request(turns) do
    case turns |> Enum.with_index() |> Enum.filter(&(elem(&1, 0).role in ["request", "user"])) |> List.last() do
      {%{role: "request"} = request, index} -> List.replace_at(turns, index, %{request | open?: true})
      _ -> turns
    end
  end

  # USD with cents; tiny amounts are not rounded to nothing.
  defp format_cost(cost) when cost < 0.01, do: "< $0.01"
  defp format_cost(cost), do: "$" <> :erlang.float_to_binary(cost, decimals: 2)

  defp language_label(code) when is_binary(code) do
    case Enum.find(Brando.config(:languages) || [], &(to_string(&1[:value]) == code)) do
      nil -> String.upcase(code)
      language -> Brando.Content.Transfer.Labels.language(code, language[:text])
    end
  end

  defp language_label(conversation),
    do: language_label(to_string((conversation && conversation.language) || Brando.Languages.default_language()))

  defp put_toast(socket, level, message) do
    BrandoAdmin.Toast.send_to(socket.assigns.current_user, message, %{
      level: if(level == :error, do: :error, else: :success),
      type: :notification
    })

    socket
  end

  # Where a proposal came from, when that was not this Assistant.
  defp origin_label(%{origin: "mcp", client: client}) when is_binary(client),
    do: gettext("From %{client} via MCP", client: client)

  defp origin_label(%{origin: "mcp"}), do: gettext("From a tool via MCP")
  defp origin_label(%{conversation_id: nil, origin: nil}), do: gettext("From outside the Assistant")
  defp origin_label(_proposal), do: nil

  defp connected_state(%{status: "applied", auto_applied_grant_id: id}) when is_integer(id), do: "auto_applied"
  defp connected_state(%{status: status}) when status in ~w(applied undone), do: status

  defp connected_state(record) do
    if DateTime.compare(record.expires_at, DateTime.utc_now()) == :lt, do: "expired", else: "waiting"
  end

  defp stale_label(:superseded),
    do: gettext("A newer version of this proposal arrived. This one can no longer be applied.")

  defp stale_label(:applied), do: gettext("This proposal was applied elsewhere, so it is no longer under review.")
  defp stale_label(:cancelled), do: gettext("This proposal was discarded, so it can no longer be applied.")
  defp stale_label(:undone), do: gettext("This proposal was undone elsewhere.")

  defp stale_label(:expired),
    do: gettext("This proposal expired, so it can no longer be applied. Ask the tool to prepare it again.")

  defp connected_state_tone("waiting"), do: "badge--ai"
  defp connected_state_tone(state) when state in ~w(applied auto_applied), do: "badge--success"
  defp connected_state_tone(_state), do: nil

  defp connected_state_label("waiting"), do: gettext("Waiting for review")
  defp connected_state_label("applied"), do: gettext("Applied")
  defp connected_state_label("auto_applied"), do: gettext("Applied automatically")
  defp connected_state_label("undone"), do: gettext("Undone")
  defp connected_state_label("expired"), do: gettext("Expired")

  # This user's approval of the version stays when applying it failed and
  # rolled back, so a retry applies it again; an applied version returns its
  # receipt, so a second tab's click writes nothing more. `apply/4` checks
  # the entries and modules again either way.
  defp approve(id, version, user) do
    case Proposals.get(id, user) do
      {:ok, %{version: ^version, status: status} = proposal} when status in ~w(approved applied) -> {:ok, proposal}
      _ -> Proposals.approve(id, version, user)
    end
  end

  # A stopping run still holds the conversation: it may write to it until
  # its call in flight returns.
  defp running?(%{status: status}) when status in ~w(running stopping), do: true
  defp running?(_), do: false

  defp stopping?(%{status: "stopping"}), do: true
  defp stopping?(_), do: false

  # The run on screen and its progress line: what it does while it runs,
  # "Stopping…" while it winds down, nothing once it is done.
  defp assign_run(socket, run) do
    progress =
      case run do
        %{status: "running"} -> socket.assigns[:progress] || gettext("Thinking")
        %{status: "stopping"} -> gettext("Stopping…")
        _ -> nil
      end

    socket |> assign(run: run, progress: progress) |> watch_run()
  end

  defp watch_run(socket) do
    if connected?(socket) and running?(socket.assigns.run) and is_nil(socket.assigns[:run_check]),
      do: assign(socket, :run_check, Process.send_after(self(), :check_run, Agent.heartbeat())),
      else: socket
  end

  # What the proposal on screen became since it was read
  defp stale_title(:superseded), do: gettext("Replaced by a newer version")
  defp stale_title(:applied), do: gettext("Applied")
  defp stale_title(:cancelled), do: gettext("Discarded")
  defp stale_title(:undone), do: gettext("Undone")
  defp stale_title(:expired), do: gettext("Expired")

  defp proposal_title(%{status: "undone"}, _receipt), do: gettext("Undone")
  defp proposal_title(_proposal, receipt) when not is_nil(receipt), do: gettext("Applied")

  defp proposal_title(proposal, _receipt) do
    cond do
      proposal.status == "cancelled" -> gettext("Discarded")
      proposal.status == "superseded" -> gettext("Replaced by a newer version")
      proposal.problems != [] -> gettext("Needs changes")
      true -> gettext("Ready for your review")
    end
  end

  defp counts(effects) do
    creates = effect_count(effects, :creates)
    updates = effect_count(effects, :updates)
    inserted_blocks = effect_count(effects, :inserted_blocks)
    updated_blocks = effect_count(effects, :updated_blocks)
    moved_blocks = effect_count(effects, :moved_blocks)
    deletions = effect_count(effects, :deletions)
    replaced = effect_count(effects, :replaced_images)

    [
      {creates, ngettext("new entry", "new entries", creates)},
      {updates, ngettext("updated entry", "updated entries", updates)},
      {inserted_blocks, ngettext("new block", "new blocks", inserted_blocks)},
      {updated_blocks, ngettext("changed block", "changed blocks", updated_blocks)},
      {moved_blocks, ngettext("moved block", "moved blocks", moved_blocks)},
      {deletions, ngettext("deletion", "deletions", deletions)},
      {replaced, ngettext("replaced image file", "replaced image files", replaced)}
    ]
    # Deletions are always shown: "0 deletions" is a fact worth stating, but
    # not of a proposal that only replaces image files.
    |> Enum.with_index()
    |> Enum.filter(fn {{count, _}, index} -> count > 0 or (index == 5 and (creates + updates > 0 or replaced == 0)) end)
    |> Enum.map(&elem(&1, 0))
  end

  defp effect_count(effects, key), do: effects[key] || 0

  defp entry_change_count(effects), do: effect_count(effects, :creates) + effect_count(effects, :updates)

  # A change can be left out while the proposal is under review, and
  # while something else would remain.
  defp can_leave_out?(assigns) do
    !assigns.shared and is_nil(assigns.receipt) and assigns.proposal.status in ~w(pending approved) and
      is_nil(assigns[:stale]) and !expired?(assigns.proposal) and length(assigns.proposal.operations) > 1 and
      !running?(assigns.run)
  end

  defp entry_summary(effects) do
    [
      (effects[:creates] || 0) > 0 && ngettext("%{count} new entry", "%{count} new entries", effects[:creates]),
      (effects[:updates] || 0) > 0 && ngettext("%{count} updated entry", "%{count} updated entries", effects[:updates]),
      (effects[:replaced_images] || 0) > 0 &&
        ngettext("%{count} image file replaced", "%{count} image files replaced", effects[:replaced_images])
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp block_summary(effects) do
    [
      (effects[:inserted_blocks] || 0) > 0 &&
        ngettext("%{count} new block", "%{count} new blocks", effects[:inserted_blocks]),
      (effects[:updated_blocks] || 0) > 0 &&
        ngettext("%{count} changed block", "%{count} changed blocks", effects[:updated_blocks]),
      (effects[:moved_blocks] || 0) > 0 &&
        ngettext("%{count} moved block", "%{count} moved blocks", effects[:moved_blocks]),
      if((effects[:deletions] || 0) > 0,
        do: ngettext("%{count} deletion", "%{count} deletions", effects[:deletions]),
        else: gettext("no deletions")
      )
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  # The media a proposal places, as `{kind, id}`.
  defp used_aliases(nil), do: nil

  defp used_aliases(proposal) do
    fields =
      for %Proposals.CreateEntry{fields: fields} <- proposal.operations,
          {name, id} <- fields,
          is_integer(id) and String.ends_with?(name, "image_id"),
          do: {:image, id}

    placed =
      for op <- proposal.operations,
          asset <- Map.values(Map.get(op, :media) || %{}) ++ List.wrap(Map.get(op, :asset)),
          do: asset

    MapSet.new(fields ++ placed)
  end

  defp used?(used, item), do: item["id"] && MapSet.member?(used, {to_kind(item["kind"]), item["id"]})

  defp attached_count(nil), do: 0
  defp attached_count(conversation), do: length(conversation.attachments)

  defp media_map({kind, id}), do: %{kind: kind, id: id}

  # The block editor labels the usual field "Blocks"; others by their name.
  defp field_label("blocks"), do: gettext("Blocks")
  defp field_label(field), do: humanize(field)

  defp humanize(name), do: name |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp apply_label(0, 0, replaced) when replaced > 0,
    do: ngettext("Replace %{count} image file", "Replace %{count} image files", replaced)

  defp apply_label(changes, live, replaced) when replaced > 0,
    do:
      apply_label(changes, live, 0) <>
        " · " <> ngettext("replace %{count} image file", "replace %{count} image files", replaced)

  defp apply_label(changes, 0, _replaced),
    do: ngettext("Apply %{count} entry change", "Apply %{count} entry changes", changes)

  defp apply_label(changes, live, _replaced) do
    ngettext("Apply %{count} entry change", "Apply %{count} entry changes", changes) <>
      " · " <> ngettext("affects %{count} live page", "affects %{count} live pages", live)
  end

  # Media the user attached is named by its alias and file; other library
  # media by kind and id.
  # An attachment by its alias, other media by its title.
  defp media_label(%{kind: kind, id: id}, aliases, loaded) do
    case {aliases[{to_kind(kind), id}], loaded[{to_kind(kind), id}]} do
      {%{"alias" => alias, "label" => label}, _} -> Enum.join(Enum.reject([alias, label], &(&1 in [nil, ""])), " · ")
      {_, %{label: label}} when label not in [nil, ""] -> label
      _ -> "#{kind} ##{id}"
    end
  end

  defp aliases(nil), do: %{}

  defp aliases(conversation) do
    for %{"id" => id} = attachment <- conversation.attachments, id, into: %{} do
      {{to_kind(attachment["kind"]), id}, attachment}
    end
  end

  defp to_kind(kind) when kind in [:image, "image"], do: :image
  defp to_kind(kind) when kind in [:video, "video"], do: :video
  defp to_kind(_), do: nil

  defp attached(aliases, kind), do: Enum.count(aliases, fn {{k, _}, _} -> k == to_kind(kind) end)

  defp topic(conversation_id), do: Brando.Tenant.Topic.scoped("brando:ai_agent:#{conversation_id}")

  defp scope_label(socket) do
    site = socket.assigns[:current_site]
    environment = socket.assigns[:current_environment]

    [site && (site.name || site.key), environment && (Map.get(environment, :name) || Map.get(environment, :key))]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" / ")
    |> case do
      "" -> Brando.config(:app_name) || gettext("Current site")
      label -> label
    end
  end
end
