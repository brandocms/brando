defmodule BrandoAdmin.Components.Form.DraftRecoveryComponent do
  @moduledoc """
  The form's recovery-copy status and panel, in a component of its own.

  The state changes as the editor types. Rendered in the form's own template,
  each change put the form in the diff, and LiveView then patched the whole
  form: tens of thousands of elements on a case with blocks, 70-100 ms per
  edit. Here only this component is patched. The form hands the state over
  with `send_update/2` from `Drafts.put_draft/2`; `seed` is the state at the
  form's first render, before the component existed to receive it.
  """
  use Phoenix.LiveComponent

  @before_compile BrandoAdmin.Authorization.EventGuard

  alias BrandoAdmin.Components.Form.DraftRecovery

  @doc "The component id for the form with `form_id`."
  def id(form_id), do: "#{form_id}-draft-recovery-component"

  @doc "The id of the form's save state (`:toolbar` or `:status`) beside Save."
  def status_id(form_id), do: "#{form_id}-save-state-component"

  def details_id(form_id), do: "#{form_id}-save-details-component"

  def over_id(form_id), do: "#{form_id}-draft-over-component"

  def mount(socket), do: {:ok, socket |> assign(:state, nil) |> assign(:part, :all) |> assign(:saved_at, nil)}

  def update(%{state: state}, socket), do: {:ok, put_state(socket, state)}

  # From the form's render. The seed only fills an empty state: a re-render of
  # the form passes the same, older seed, which must not undo a newer state.
  def update(assigns, socket) do
    {seed, assigns} = Map.pop(assigns, :seed)

    socket = assign(socket, assigns)
    socket = if is_nil(socket.assigns.state), do: put_state(socket, seed), else: socket

    {:ok, socket}
  end

  # Only patch the part whose visible state changed, e.g. the first "Saving…"
  # in a run.
  defp put_state(socket, state), do: assign(socket, :state, visible(state, socket.assigns.part))

  defp visible(nil, _part), do: nil

  defp visible(state, :panels),
    do:
      Map.take(
        state,
        ~w(open? offers selected error compatible? preview issues unavailable in_review passed held new_type)a
      )

  defp visible(state, :over), do: Map.take(state, ~w(open? notice taken_out)a)
  defp visible(%{status: status}, :details) when status in [:error, :refused], do: %{status: status}
  defp visible(_state, :details), do: %{}
  defp visible(state, :all), do: state
  defp visible(state, _status), do: Map.take(state, ~w(status unsaved? saved_at offers open? notice theirs)a)

  def render(assigns) do
    ~H"""
    <%!-- A stateful component needs a static root tag; `display: contents`
          keeps the form's layout as it was without it. --%>
    <div class="draft-recovery-host" style="display: contents">
      <DraftRecovery.render
        id={@dom_id}
        part={@part}
        state={@state}
        saved_at={@saved_at}
        target={@target}
        entry_id={@entry_id}
      />
    </div>
    """
  end
end
