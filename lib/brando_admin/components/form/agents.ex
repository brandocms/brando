defmodule BrandoAdmin.Components.Form.Agents do
  @moduledoc """
  The part of the presence row that changes independently of the editors.
  Subscribe on the resolved entry before reading either indicator. An
  agent leaving doesn't clear a proposal that still waits for review.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.AgentPresence
  alias Brando.Authorization.Boundary
  alias Brando.Content.Proposals.Pending
  alias Brando.Tenant.Topic
  alias Phoenix.PubSub

  def update(%{refresh: source}, socket), do: {:ok, refresh(socket, source)}

  def update(assigns, socket) do
    entry_changed? = socket.assigns[:entry_id] != assigns.entry_id or socket.assigns[:schema] != assigns.schema
    reload? = entry_changed? or socket.assigns[:read_generation] != assigns.read_generation

    if entry_changed? and connected?(socket), do: subscribe(socket.assigns, assigns)

    socket = assign(socket, assigns)
    {:ok, if(reload?, do: refresh(socket, :all), else: socket)}
  end

  # A form query can resolve a route key other than the record's id.
  defp subscribe(previous, current) do
    for event <- ~w(agents proposals) do
      if previous[:entry_id] do
        PubSub.unsubscribe(Brando.pubsub(), Topic.entry(event, previous.schema, previous.entry_id))
      end

      PubSub.subscribe(Brando.pubsub(), Topic.entry(event, current.schema, current.entry_id))
    end
  end

  # Permission to edit can outlast permission to read. Check the record
  # again on each notification and expiry, even before a form redraw.
  defp refresh(socket, source) do
    %{schema: schema, entry_id: id, current_user: user} = socket.assigns

    if Boundary.admin_record(:read, schema, id) == :ok do
      socket = if source == Pending, do: socket, else: assign(socket, :agents, AgentPresence.list(schema, id))
      if source == AgentPresence, do: socket, else: put_proposals(socket, Pending.list(schema, id, user))
    else
      socket |> assign(:agents, []) |> put_proposals([])
    end
  end

  defp put_proposals(socket, pending) do
    if timer = socket.assigns[:timer], do: Process.cancel_timer(timer)

    timer =
      if pending != [] do
        next = pending |> Enum.map(& &1.expires_at) |> Enum.min(DateTime)
        delay = max(1, DateTime.diff(next, DateTime.utc_now(), :millisecond) + 1)
        send_update_after(socket.assigns.myself, [refresh: Pending], delay)
      end

    own = for %{id: id} when not is_nil(id) <- pending, do: id
    links = if own != [] and BrandoAdmin.Authorization.allowed?(:use, :assistant), do: own, else: []
    hint = if own == links, do: gettext("Ask the owner for a review link.")
    assign(socket, timer: timer, links: links, private_count: length(pending) - length(links), private_hint: hint)
  end

  def render(assigns) do
    ~H"""
    <div class="entry-agents" hidden={@agents == [] and @links == [] and @private_count == 0}>
      <span
        :for={agent <- @agents}
        class="agent-avatar"
        role="img"
        tabindex="0"
        aria-label={agent_label(agent)}
        data-tooltip={agent_label(agent)}
      >
        <.icon name="bot" />
      </span>
      <%!-- Open separately so the form stays open. The Assistant route checks
            access again and reads the proposal as the signed-in owner. --%>
      <a
        :for={{id, index} <- Enum.with_index(@links, 1)}
        class="btn btn--sm pending-proposal"
        href={"/admin/assistant/connected/#{id}"}
        target="_blank"
        rel="noopener"
        data-tooltip={gettext("Open proposal")}
      >
        <.icon name="file-pen-line" />
        {if length(@links) == 1, do: pending_label(1), else: gettext("Proposal %{number}", number: index)}
      </a>
      <span
        :if={@private_count > 0}
        class="badge badge--ai pending-proposal"
        tabindex={@private_hint && "0"}
        data-tooltip={@private_hint}
      >
        {pending_label(@private_count)}
      </span>
    </div>
    """
  end

  defp pending_label(count), do: ngettext("Pending proposal", "%{count} pending proposals", count)

  defp agent_label(%{source: :mcp, name: name, actor: actor}),
    do: gettext("%{client} · via MCP for %{name}", client: name || gettext("Connected tool"), name: actor)

  defp agent_label(%{name: name, actor: actor}), do: gettext("%{agent} · for %{name}", agent: name, name: actor)
end
