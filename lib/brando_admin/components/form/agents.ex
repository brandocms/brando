defmodule BrandoAdmin.Components.Form.Agents do
  @moduledoc """
  The part of the presence row that changes independently of the editors.
  The form subscribes before this component reads the initial state. An
  agent leaving doesn't clear a proposal that still waits for review.
  """
  use BrandoAdmin, :live_component
  use Gettext, backend: Brando.Gettext

  alias Brando.AgentPresence
  alias Brando.Content.Proposals.Pending

  def update(%{refresh: AgentPresence}, socket), do: {:ok, agents(socket)}
  def update(%{refresh: Pending}, socket), do: {:ok, proposals(socket)}

  def update(assigns, socket) do
    reload? = socket.assigns[:entry_id] != assigns.entry_id or socket.assigns[:read_generation] != assigns.read_generation
    socket = assign(socket, assigns)
    {:ok, if(reload?, do: socket |> agents() |> proposals(), else: socket)}
  end

  defp agents(socket) do
    %{schema: schema, entry_id: id} = socket.assigns
    assign(socket, :agents, AgentPresence.list(schema, id))
  end

  defp proposals(socket) do
    %{schema: schema, entry_id: id, current_user: user} = socket.assigns
    pending = Pending.list(schema, id, user)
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
