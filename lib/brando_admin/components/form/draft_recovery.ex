defmodule BrandoAdmin.Components.Form.DraftRecovery do
  @moduledoc false
  use Phoenix.Component
  use Gettext, backend: Brando.Gettext
  alias BrandoAdmin.Components.Form.TypedOver
  alias BrandoAdmin.Components.TextDiff
  alias Phoenix.LiveView.JS

  attr :id, :string, required: true

  attr :state, :any, required: true
  attr :target, :any, required: true
  attr :entry_id, :any, default: nil

  attr :part, :atom,
    default: :all,
    values: [:all, :status, :toolbar, :details, :panels, :over],
    doc: """
    `:toolbar` is compact with `:details` below it; `:status` is the full save-bar state; `:panels` is
    recovery, and `:over` what comes of it while its editor works, for the place over the page
    """

  attr :saved_at, :any, default: nil, doc: "When the entry was last saved, for \"Saved 23:20\""

  def render(%{part: part} = assigns) when part in [:status, :toolbar] do
    ~H"""
    <div
      id={@id}
      class="draft-save-state"
      data-state={save_state(@state, @saved_at)}
      data-theirs={theirs(@state) != nil}
      data-tooltip={status(@state)}
    >
      <.save_status state={@state} saved_at={@saved_at} target={@target} compact={@part == :toolbar} />
    </div>
    """
  end

  def render(%{part: :details} = assigns) do
    ~H"""
    <div id={@id} class="form-save-details">
      <p :if={save_state(@state) == "error"} class="draft-save-message draft-online-status">{status(@state)}</p>
      <p class="draft-save-message draft-offline-status" role="status"><.offline_message /></p>
    </div>
    """
  end

  def render(%{part: :over} = assigns) do
    ~H"""
    <div :if={@state && !@state.open?} id={@id} class="draft-recovery">
      <.typed_over :if={@state[:notice]} notice={@state.notice} target={@target} />
      <.taken_out :if={@state[:taken_out]} out={@state.taken_out} target={@target} />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <section
      id={@id}
      class="draft-recovery"
      aria-label={gettext("Recovery copies")}
      data-testid="draft-recovery"
    >
      <div :if={@part == :all} class="draft-save-state" data-state={save_state(@state, @saved_at)} title={status(@state)}>
        <.save_status state={@state} saved_at={@saved_at} target={@target} />
      </div>

      <.notice :if={@state && !@state.open?} state={@state} offer={offer(@state)} target={@target} />

      <div :if={@state && @state.open?} class="draft-recovery-panel" data-testid="draft-panel">
        <header class="draft-panel-header">
          <span class="draft-heading-icon"><Brando.HTML.Icon.icon name="rotate-ccw-clock" class="draft-icon" /></span>
          <div class="draft-heading">
            <h2>{gettext("Recover unsaved changes")}</h2>
            <p :if={!gone?(@state.selected)}>
              {gettext(
                "Review your changes, then bring them back into the editor. Your saved entry changes only when you save."
              )}
            </p>
          </div>
          <button
            type="button"
            class="btn btn--quiet btn--icon draft-close"
            phx-click="draft_dismiss"
            phx-target={@target}
            aria-label={gettext("Close recovery panel")}
            data-tooltip={gettext("Close recovery panel")}
          >
            <Brando.HTML.Icon.icon name="x" class="draft-icon" />
          </button>
        </header>

        <div class="draft-panel-body">
          <div class="draft-copy-section">
            <h3 :if={match?([_, _ | _], @state.offers)} class="draft-section-label">{gettext("Choose one of them")}</h3>
            <div class="draft-copy-list">
              <table class="draft-copy-table" aria-label={gettext("Recovery copies")}>
                <thead>
                  <tr>
                    <th scope="col">{gettext("Entry")}</th>
                    <th scope="col">{gettext("Last changed")}</th>
                    <th scope="col">{gettext("Content")}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    :for={copy <- @state.offers}
                    id={"#{@id}-copy-#{copy.id}"}
                    class={selected?(@state, copy) && "draft-copy-selected"}
                  >
                    <th scope="row">
                      <button
                        type="button"
                        class="draft-copy"
                        aria-pressed={to_string(selected?(@state, copy))}
                        phx-click="draft_review"
                        phx-value-id={copy.id}
                        phx-target={@target}
                      >
                        <span class="draft-copy-indicator"><Brando.HTML.Icon.icon name="check" class="draft-icon" /></span>
                        <span class="draft-copy-title">{copy.title || gettext("Untitled entry")}</span>
                      </button>
                      <span :if={copy.attempted_at} class="draft-copy-reviewed">{gettext("Previously reviewed")}</span>
                    </th>
                    <td>
                      <BrandoAdmin.Dates.time at={copy.updated_at} format={:long} />
                    </td>
                    <td class="draft-copy-contents">{content_summary(copy.blocks)}</td>
                  </tr>
                </tbody>
              </table>
            </div>
          </div>

          <div :if={@state.error} class="draft-error" role="alert">
            <Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />
            <div>
              <h3>{gettext("This copy needs attention")}</h3>
              <p>{@state.error}</p>
            </div>
          </div>

          <div :if={@state.unavailable != []} class="draft-error" role="status" data-testid="draft-unavailable-assets">
            <Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />
            <div>
              <h3>{gettext("Some media is no longer available")}</h3>
              <p>
                {gettext(
                  "Images, files or videos in these locations were trashed or deleted. Saved selections were kept. New fields were left empty and empty gallery items were skipped. Numbers refer to positions in the copy."
                )}
              </p>
              <ul>
                <li :for={{field, label} <- @state.unavailable} data-field={field}><strong>{label}</strong></li>
              </ul>
            </div>
          </div>

          <div :if={@state.selected} class="draft-selected-content">
            <div class="draft-preview-heading">
              <div>
                <h3>{gettext("Content changes")}</h3>
                <p :if={!@state.selected[:apart?]}>
                  {gettext("What is saved, and what you had written.")}
                </p>
                <p :if={@state.selected[:apart?]}>{gettext("What is in the entry now, and what you typed.")}</p>
                <p :if={@state.selected.typed_in} data-testid="draft-typed-in">
                  {gettext(
                    "This was typed in version %{number} while it was open in the editor. Restoring puts it in the entry itself.",
                    number: @state.selected.typed_in
                  )}
                </p>
              </div>
              <div class="draft-actions">
                <.copy_button
                  id={"#{@id}-copy-text-#{@state.selected.id}"}
                  source={"#{@id}-preview"}
                  label={gettext("Copy text")}
                />
              </div>
            </div>
            <div :if={@state.selected.stays} class="draft-error" role="status" data-testid="draft-stays">
              <Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />
              <div>
                <h3 :if={@state.selected.stays == :all}>{gettext("What this was in is gone")}</h3>
                <h3 :if={@state.selected.stays == :some}>{gettext("What some of this was in is gone")}</h3>
                <p>{gettext("It can’t go back by itself. Copy what you need.")}</p>
              </div>
            </div>
            <div :if={@state.selected.review_only?} class="draft-error" role="status" data-testid="draft-review-only">
              <Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />
              <div :if={@state.selected.made_in}>
                <h3>{gettext("Made in revision %{number}", number: @state.selected.made_in)}</h3>
                <p>
                  {gettext(
                    "Brando was updated while that revision was open as a working copy, and this can't be restored. Open the revision again, and copy or download what you need from here."
                  )}
                </p>
              </div>
              <div :if={!@state.selected.made_in}>
                <h3>{gettext("This environment's content has been replaced")}</h3>
                <p>
                  {gettext(
                    "The changes were made to the content that was here before. Copy or download what you need: they can't be restored."
                  )}
                </p>
              </div>
            </div>
            <div
              :if={@state.selected.saved_since != [] or @state.selected.possibly_saved?}
              class="draft-error"
              role="status"
              data-testid="draft-saved-since"
            >
              <Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />
              <div>
                <h3>{gettext("The saved entry has changed")}</h3>
                <p :if={@state.selected.saved_since != []}>
                  {gettext("These fields have been saved since you changed them. Restoring replaces them in the editor.")}
                </p>
                <ul :if={@state.selected.saved_since != []}>
                  <li :for={label <- @state.selected.saved_since}><strong>{label}</strong></li>
                </ul>
                <p :if={@state.selected.possibly_saved?}>
                  {gettext("A save may have stored some of these changes before it was interrupted.")}
                </p>
              </div>
            </div>
            <.pick_list :if={picks(@state) != []} items={picks(@state)} passed={@state.passed} target={@target} />
            <.content_preview id={"#{@id}-preview"} sections={@state.preview} compared={compared(@state.selected)} />
            <details
              id={"#{@id}-inspector"}
              class="draft-inspector draft-raw-content"
              phx-mounted={JS.ignore_attributes("open")}
            >
              <summary>
                <Brando.HTML.Icon.icon name="chevron-right" class="draft-icon" />{gettext("All of it, as data (JSON)")}
              </summary>
              <div class="draft-raw-toolbar">
                <p>{gettext("Includes all stored values and technical details.")}</p>
                <a
                  id={"#{@id}-download"}
                  phx-hook="Brando.DraftPayload"
                  class="btn btn--sm"
                  download="entry-recovery.json"
                  href={"data:application/json;base64," <> Base.encode64(Jason.encode!(@state.selected.payload, pretty: true))}
                >
                  <Brando.HTML.Icon.icon name="download" class="draft-icon" />{gettext("Download JSON")}
                </a>
                <.copy_button
                  id={"#{@id}-copy-json-#{@state.selected.id}"}
                  source={"#{@id}-payload"}
                  label={gettext("Copy JSON")}
                />
              </div>
              <pre id={"#{@id}-payload"} class="draft-payload" tabindex="0" phx-update="ignore"></pre>
            </details>

            <article :for={{issue, index} <- Enum.with_index(@state.issues)} class="draft-block-issue">
              <h3><Brando.HTML.Icon.icon name="triangle-alert" class="draft-icon" />{gettext("Block needs review")}</h3>
              <p :for={reason <- issue.reasons}>{reason}</p>
              <details
                id={"#{@id}-issue-#{@state.selected.id}-#{index}"}
                class="draft-inspector"
                phx-mounted={JS.ignore_attributes("open")}
              >
                <summary>
                  <Brando.HTML.Icon.icon name="chevron-right" class="draft-icon" />{gettext("Recover this block’s content")}
                </summary>
                <pre class="draft-payload" tabindex="0">{Jason.encode!(issue.content, pretty: true)}</pre>
              </details>
            </article>

            <p :if={!gone?(@state.selected)} class="draft-retention-note">
              <Brando.HTML.Icon.icon name="shield-check" class="draft-icon" />
              {gettext("What you had written stays here if this fails, or if you start fresh.")}
            </p>
          </div>
        </div>

        <footer class="draft-panel-footer">
          <button
            :if={@state.selected}
            type="button"
            class="btn btn--quiet btn--danger"
            phx-click="draft_discard"
            phx-value-id={@state.selected.id}
            phx-target={@target}
            data-confirm={gettext("Discard what you had written?")}
          >
            {gettext("Discard")}
          </button>
          <div class="draft-actions">
            <button type="button" class="btn" phx-click="draft_clean" phx-target={@target}>
              {if @entry_id, do: gettext("Open saved version"), else: gettext("Start fresh")}
            </button>
            <button
              :if={@state.selected && @state.compatible?}
              type="button"
              class="btn"
              phx-click="draft_restore_compatible"
              phx-value-id={@state.selected.id}
              phx-target={@target}
            >
              {gettext("Restore compatible content")}
            </button>
            <button
              :if={@state.selected && !@state.selected.review_only? && !gone?(@state.selected)}
              type="button"
              class="btn btn--primary"
              phx-click="draft_restore"
              phx-value-id={@state.selected.id}
              phx-value-shown={@state.in_review && TypedOver.print(@state.in_review)}
              phx-target={@target}
              phx-disable-with={gettext("Checking copy…")}
              disabled={none_picked?(@state)}
            >
              {restore_label(@state)}
            </button>
          </div>
        </footer>
      </div>
    </section>
    """
  end

  # The latest that its editor hasn't put away. What this form's own draft has on offer is
  # what somebody took out (`taken_out/1`).
  defp offer(state), do: Enum.find(state.offers, &(is_nil(&1.dismissed_at) and !&1[:over?] and &1.id != state[:held]))

  attr :state, :map, required: true
  attr :offer, :map, required: true
  attr :target, :any, required: true

  defp notice(%{offer: nil} = assigns), do: ~H""

  # From last time. What was begun on of a new entry has nothing to be compared with, and
  # can go right in.
  defp notice(assigns) do
    one? = match?([_], Enum.filter(assigns.state.offers, &is_nil(&1.dismissed_at)))
    assigns = assign(assigns, :go_on?, one? and assigns.state[:new_type] != nil and !assigns.offer.review_only?)

    ~H"""
    <div class="draft-recovery-notice" data-testid="draft-notice">
      <div class="draft-notice-content">
        <span class="draft-heading-icon"><Brando.HTML.Icon.icon name="rotate-ccw-clock" class="draft-icon" /></span>
        <div :if={!@state[:new_type]}>
          <h2>{gettext("Pick up where you left off")}</h2>
          <p>{gettext("You have unsaved changes from %{when}.", when: BrandoAdmin.Dates.said(@offer.updated_at))}</p>
        </div>
        <div :if={@state[:new_type]}>
          <h2>{begun(@state.new_type, @offer.title)}</h2>
          <p>{gettext("It is from %{when}, and isn’t saved.", when: BrandoAdmin.Dates.said(@offer.updated_at))}</p>
        </div>
      </div>
      <div class="draft-actions">
        <button
          :if={@go_on?}
          type="button"
          class="btn btn--primary"
          phx-click="draft_restore"
          phx-value-id={@offer.id}
          phx-target={@target}
        >
          {pgettext("offer of unsaved work", "Continue")}
        </button>
        <button
          type="button"
          class={["btn", !@go_on? && "btn--primary"]}
          phx-click="draft_open"
          phx-value-id={@offer.id}
          phx-target={@target}
        >
          {gettext("Have a look")}
        </button>
        <button type="button" class="btn" phx-click="draft_dismiss" phx-target={@target}>
          {if @state[:new_type], do: gettext("Start over"), else: gettext("Continue without it")}
        </button>
      </div>
    </div>
    """
  end

  attr :out, :map, required: true
  attr :target, :any, required: true

  # What a colleague has done to what this editor was writing in: who did it, and then what
  # there is to do
  defp taken_out(assigns) do
    ~H"""
    <div class="draft-recovery-notice draft-typed-over" role="status" data-testid="taken-out">
      <div class="draft-notice-content">
        <span class="draft-heading-icon"><Brando.HTML.Icon.icon name="users" class="draft-icon" /></span>
        <div>
          <h2>{taken_out_by(@out)}</h2>
          <p :if={@out.text?}>{gettext("Your text is kept.")}</p>
        </div>
      </div>
      <div class="draft-actions">
        <button
          :if={@out[:state] == :here}
          type="button"
          class="btn btn--primary"
          phx-click="put_back"
          phx-value-uid={hd(@out.uids)}
          phx-target={@target}
        >
          {gettext("Put it back")}
        </button>
        <button
          :if={@out[:offer]}
          type="button"
          class="btn btn--primary"
          phx-click="draft_open"
          phx-value-id={@out.offer}
          phx-target={@target}
        >
          {gettext("Have a look")}
        </button>
        <button
          type="button"
          class="btn"
          phx-click="leave_out"
          phx-value-uid={@out[:state] == :here && hd(@out.uids)}
          phx-target={@target}
        >
          {gettext("Discard")}
        </button>
      </div>
    </div>
    """
  end

  defp taken_out_by(%{source?: true}), do: gettext("The block you were writing in was removed from the original")
  defp taken_out_by(%{name: nil}), do: gettext("The block you were writing in was deleted")
  defp taken_out_by(%{name: name}), do: gettext("%{name} deleted the block you were writing in", name: name)
  defp taken_out_by(_rows), do: gettext("Somebody else took out what you were writing in")

  defp begun(type, nil), do: gettext("You’ve started a new %{type}", type: type)
  defp begun(type, title), do: gettext("You’ve started a new %{type}: “%{title}”", type: type, title: title)

  attr :notice, :map, required: true
  attr :target, :any, required: true

  # What this editor typed where a colleague's change stays (`TypedOver`)
  defp typed_over(assigns) do
    assigns = assign(assigns, told(assigns.notice))

    ~H"""
    <div class="draft-recovery-notice draft-typed-over" role="status" data-testid="typed-over">
      <div class="draft-notice-content">
        <span class="draft-heading-icon"><Brando.HTML.Icon.icon name="users" class="draft-icon" /></span>
        <div>
          <h2><.names sentence={@sentence} items={@items} /></h2>
          <p>{@kept}</p>
        </div>
      </div>
      <div class="draft-actions">
        <button
          type="button"
          class="btn btn--primary"
          phx-click="typed_over_use"
          phx-value-shown={@notice.shown}
          phx-target={@target}
          phx-disable-with={gettext("Use mine")}
          data-action="use"
        >
          {gettext("Use mine")}
        </button>
        <button
          type="button"
          class="btn"
          phx-click="typed_over_keep"
          phx-value-shown={@notice.shown}
          phx-target={@target}
          data-action="keep"
        >
          {gettext("Keep theirs")}
        </button>
        <button
          type="button"
          class={["btn", length(@notice.items) == 1 && "btn--quiet"]}
          phx-click="draft_open"
          phx-value-id={hd(@notice.items).offer}
          phx-target={@target}
          data-action="compare"
        >
          {gettext("Compare")}
        </button>
      </div>
    </div>
    """
  end

  defp told(%{here?: false, name: name, items: items}) do
    sentence =
      if name,
        do: gettext("%{name} changed %{fields} while you were away", name: name, fields: "\0"),
        else: gettext("Somebody else changed %{fields} while you were away", fields: "\0")

    %{items: items, sentence: sentence, kept: gettext("Their version is in the entry now, and yours is kept.")}
  end

  defp told(%{name: name, items: items}) do
    count = length(items)
    items = if count == 1, do: [%{hd(items) | label: gettext("this text")}], else: items

    {sentence, kept} =
      if name do
        {ngettext(
           "%{name} changed %{fields} while you were writing in it",
           "%{name} changed %{fields} while you were writing in them",
           count,
           name: name,
           fields: "\0"
         ), gettext("%{name}’s version is there now, and yours is kept.", name: name)}
      else
        {ngettext(
           "Somebody changed %{fields} while you were writing in it",
           "Somebody changed %{fields} while you were writing in them",
           count,
           fields: "\0"
         ), gettext("That version is there now, and yours is kept.")}
      end

    %{items: items, sentence: sentence, kept: kept}
  end

  attr :sentence, :string, required: true, doc: "what is said of them, with a zero byte where they go"
  attr :items, :list, required: true, doc: "`TypedOver.item/0`s"
  attr :visited, :any, default: nil, doc: "what a click does besides, given the JS commands and the item"
  attr :more, :any, default: nil, doc: "what a click on the rest does"

  @doc "Three places that a notice is about, each of which goes to itself, and how many more there are."
  def names(assigns) do
    [before, rest] = String.split(assigns.sentence, "\0")
    {items, more} = Enum.split(assigns.items, 3)
    assigns = assign(assigns, before: before, rest: rest, shown: items, count: length(more))

    ~H"""
    <span phx-no-format>{@before}<%= for {item, index} <- Enum.with_index(@shown) do %>{separator(index, length(@shown), @count)}<a href="#" class="draft-typed-over-field" phx-click={visit(item, @visited)}>{label(item, @items)}</a><% end %><%= if @count > 0 do %>{" "}<a :if={@more} href="#translation-panel" class="draft-typed-over-field" phx-click={@more}>{gettext("and %{count} more", count: @count)}</a><%= if is_nil(@more) do %>{gettext("and %{count} more", count: @count)}<% end %><% end %>{@rest}</span>
    """
  end

  # Two blocks of one module have the same name
  defp label(%{label: label, place: place}, items) do
    if place && Enum.count(items, &(&1.label == label)) > 1, do: "#{place} › #{label}", else: label
  end

  defp separator(0, _count, _more), do: ""
  defp separator(index, count, 0) when index == count - 1, do: " #{gettext("and")} "
  defp separator(_index, _count, _more), do: ", "

  defp visit(item, nil), do: visit(item.to)
  defp visit(item, visited), do: item.to |> visit() |> visited.(item)

  defp visit(%{uid: uid}), do: JS.dispatch("brando:visit-block", detail: %{uid: uid})
  defp visit(%{name: name, row: row}), do: JS.dispatch("brando:visit-field", detail: %{name: name, row: row})

  # The parts of the copy in review that a colleague has changed, when there is a choice:
  # there are several, or the one that is left isn't picked
  defp picks(%{in_review: [_, _ | _] = items}), do: items

  defp picks(%{in_review: [%{address: address}] = items, passed: passed}),
    do: if(TypedOver.key(address) in passed, do: items, else: [])

  defp picks(_state), do: []

  defp none_picked?(state) do
    items = picks(state)
    items != [] and Enum.all?(items, &(TypedOver.key(&1.address) in state.passed))
  end

  attr :items, :list, required: true
  attr :passed, :list, required: true
  attr :target, :any, required: true

  defp pick_list(assigns) do
    ~H"""
    <fieldset class="draft-picks" data-testid="typed-over-picks">
      <legend>{gettext("Use mine for")}</legend>
      <label
        :for={item <- @items}
        phx-click="typed_over_pick"
        phx-value-item={TypedOver.key(item.address)}
        phx-target={@target}
      >
        <input type="checkbox" checked={TypedOver.key(item.address) not in @passed} />
        <span>{Enum.join(List.wrap(item.place) ++ [item.label], " › ")}</span>
      </label>
    </fieldset>
    """
  end

  defp restore_label(%{selected: %{over?: true}} = state) do
    if picks(state) == [], do: gettext("Use mine"), else: gettext("Use the chosen ones")
  end

  defp restore_label(_state), do: gettext("Bring it back")

  attr :id, :string, required: true
  attr :source, :string, required: true
  attr :label, :string, required: true

  defp copy_button(assigns) do
    ~H"""
    <button id={@id} type="button" class="btn btn--sm draft-copy-content" data-draft-copy={@source} aria-label={@label}>
      <Brando.HTML.Icon.icon name="copy" class="draft-icon" />
      <span class="draft-copy-label">{@label}</span>
      <span class="draft-copy-success" role="status">{gettext("Copied")}</span>
      <span class="draft-copy-failure" role="status">{gettext("Select and copy manually")}</span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :sections, :list, required: true
  attr :compared, :string, required: true

  defp content_preview(assigns) do
    ~H"""
    <div
      id={@id}
      class="draft-content-preview"
      data-show-unchanged="false"
      tabindex="0"
      aria-label={gettext("Recovery content preview")}
    >
      <label
        id={"#{@id}-toggle"}
        class="draft-preview-toggle"
        for={"#{@id}-show-unchanged"}
        phx-update="ignore"
      >
        <input
          id={"#{@id}-show-unchanged"}
          type="checkbox"
          aria-controls={"#{@id}-sections"}
          phx-click={JS.toggle_attribute({"data-show-unchanged", "true", "false"}, to: "##{@id}")}
        />
        {gettext("Show unchanged content")}
      </label>
      <p
        :if={@sections != [] && Enum.all?(@sections, &(&1[:kind] != :order && &1.before == &1.after))}
        class="draft-preview-unchanged"
      >
        {gettext("No content changes in this preview.")}
      </p>
      <div id={"#{@id}-sections"} class="draft-preview-sections">
        <%= for {section, index} <- Enum.with_index(@sections) do %>
          <.order_diff :if={section[:kind] == :order} id={"#{@id}-order-#{index}"} section={section} />
          <TextDiff.diff
            :if={section[:kind] != :order}
            id={"#{@id}-section-#{index}"}
            label={section.title}
            before={section.before}
            after={section.after}
            description={@compared}
          />
        <% end %>
      </div>
      <p :if={@sections == []} class="draft-preview-empty">
        {gettext("There is nothing in this that can be shown as text. All of it is below, as data.")}
      </p>
    </div>
    """
  end

  defp compared(%{over?: true}), do: gettext("Theirs") <> " → " <> gettext("Yours")
  defp compared(%{apart?: true}), do: gettext("In the entry now") <> " → " <> gettext("Yours")
  defp compared(_offer), do: gettext("Saved") <> " → " <> gettext("Yours")

  attr :id, :string, required: true
  attr :section, :map, required: true

  defp order_diff(assigns) do
    ~H"""
    <section id={@id} class="draft-order-diff" aria-labelledby={@id <> "-title"}>
      <header>
        <h4 id={@id <> "-title"}>{@section.title}</h4>
        <span class="badge">{gettext("Order changed")}</span>
      </header>
      <div class="draft-order-columns" aria-hidden="true">
        <span>{gettext("Content")}</span>
        <span>{gettext("Position")}</span>
      </div>
      <ol>
        <li :for={move <- @section.moves}>
          <div class="draft-order-item">
            <img :if={move.thumbnail} src={move.thumbnail} alt="" loading="lazy" />
            <span :if={!move.thumbnail} class="draft-order-icon" aria-hidden="true">
              <Brando.HTML.Icon.icon name="arrow-up-down" />
            </span>
            <span>{move.title}</span>
          </div>
          <span
            class="draft-order-positions"
            aria-label={gettext("Moved from position %{from} to %{to}", from: move.from, to: move.to)}
          >
            <span title={gettext("Saved entry")}>{move.from}</span>
            <span aria-hidden="true">→</span>
            <span title={gettext("Recovery copy")}>{move.to}</span>
          </span>
        </li>
      </ol>
    </section>
    """
  end

  defp selected?(state, copy), do: !is_nil(state.selected) && state.selected.id == copy.id

  defp content_summary(0), do: gettext("Entry fields")
  defp content_summary(count), do: ngettext("%{count} block", "%{count} blocks", count)

  defp actionable(offers), do: Enum.filter(offers, &is_nil(&1.dismissed_at))

  defp history_label(offers) do
    case length(actionable(offers)) do
      0 -> gettext("Recovery copies")
      count -> gettext("Recovery copies (%{count})", count: count)
    end
  end

  attr :state, :any, required: true
  attr :saved_at, :any, required: true
  attr :target, :any, required: true
  attr :compact, :boolean, default: false

  # The visible label is short ("Saved 23:20", "Unsaved changes"); the
  # recovery storage's own status is read out to screen readers and shown on
  # hover, and an error is shown in full.
  defp save_status(assigns) do
    ~H"""
    <span class="draft-save-dot" aria-hidden="true"></span>
    <span class="draft-save-label draft-online-status" aria-hidden="true">
      {if @compact && save_state(@state) == "error", do: gettext("Recovery error"), else: save_label(@state, @saved_at)}
    </span>
    <span class="draft-save-detail" role="status" data-testid="draft-status">{status(@state)}</span>
    <span class="draft-offline-status" aria-hidden={@compact && "true"}>
      <%= if @compact do %>
        {gettext("Offline")}
      <% else %>
        <.offline_message />
      <% end %>
    </span>
    <span :if={@compact} class="form-tool-divider" aria-hidden="true"></span>
    <%!-- Counts only copies still waiting for a decision: a dismissed copy
          doesn't call for attention, but the button stays so it can still
          be reopened (e.g. content left out of a partial restore). --%>
    <button
      :if={@state && (@state.offers != [] or @state.open?)}
      type="button"
      class="draft-save-history"
      phx-click="draft_open"
      phx-target={@target}
      aria-expanded={to_string(@state.open?)}
      aria-label={history_label(@state.offers)}
      data-tooltip={history_label(@state.offers)}
      data-compact={@compact && "true"}
    >
      <Brando.HTML.Icon.icon name="rotate-ccw-clock" class="draft-icon" />
      <span :if={@compact && actionable(@state.offers) != []} class="draft-history-indicator" aria-hidden="true"></span>
      <span :if={!@compact}>{history_label(@state.offers)}</span>
    </button>
    """
  end

  defp offline_message(assigns) do
    ~H"""
    <span class="draft-line-lost">{line_lost()}</span><span class="draft-page-over">{page_over()}</span>
    """
  end

  @doc "Said while the page has no connection, by the save state and a toast."
  def line_lost, do: gettext("No connection. What you write is kept here until it is back.")

  @doc "The same where the server answers, and doesn't take the page back."
  def page_over,
    do: gettext("The server can't open this page again. Copy what you have written before you load it anew.")

  # "new" is clean, but not saved yet.
  defp save_state(state, saved_at) do
    case save_state(state) do
      "clean" when is_nil(saved_at) -> "new"
      key -> key
    end
  end

  @doc """
  The draft badge's save state: `"error"`, `"dirty"` while the editor has
  unsaved work, stored, on its way, or kept beside what a colleague has in its
  place, and `"clean"` when there is none.
  """
  def save_state(%{status: status}) when status in [:error, :refused], do: "error"
  def save_state(%{status: :saving}), do: "dirty"
  def save_state(%{unsaved?: true}), do: "dirty"
  def save_state(%{notice: %{}}), do: "dirty"
  def save_state(%{}), do: "clean"
  def save_state(nil), do: "clean"

  @doc "The draft badge's label: the error, \"Unsaved changes\", whose there are beside that, or when the entry was saved."
  def save_label(%{status: status} = state, _saved_at) when status in [:error, :refused], do: status(state)

  def save_label(state, saved_at) do
    cond do
      save_state(state) != "clean" -> gettext("Unsaved changes")
      theirs = theirs(state) -> theirs_label(theirs)
      true -> saved_label(saved_at)
    end
  end

  # Nothing of it can be brought back
  defp gone?(offer), do: match?(%{stays: :all}, offer)

  # With none of this editor's own, the unsaved work that is on their screen all the same
  defp theirs(state), do: if(save_state(state) == "clean", do: state && state[:theirs])

  defp theirs_label(:other_tab), do: gettext("Unsaved changes in the other tab")
  defp theirs_label(:several), do: gettext("Others have unsaved changes")
  defp theirs_label(:somebody), do: gettext("Somebody else has unsaved changes")
  defp theirs_label(name), do: gettext("%{name} has unsaved changes", name: name)

  defp saved_label(nil), do: gettext("Not saved yet")
  defp saved_label(at), do: gettext("Saved %{time}", time: BrandoAdmin.Dates.clock(at))

  defp status(nil), do: gettext("Recovery storage is unavailable")
  defp status(%{status: :error}), do: gettext("Recovery copy could not be saved — keep this editor open")

  defp status(%{status: :refused}),
    do:
      gettext(
        "This entry was deleted or replaced. Your changes can't be stored or saved here: copy them before you leave"
      )

  defp status(%{status: :saving}), do: gettext("Saving recovery copy…")

  defp status(%{unsaved?: false, notice: %{}}),
    do: gettext("What you typed isn’t saved in the entry, but it is kept as a recovery copy")

  defp status(%{unsaved?: false} = state),
    do: if(theirs = theirs(state), do: theirs_label(theirs), else: gettext("No unsaved changes in this editor"))

  defp status(%{saved_at: %DateTime{} = at}),
    do:
      gettext("Recovery copy saved at %{time} on %{date}",
        date: BrandoAdmin.Dates.short_date(at),
        time: BrandoAdmin.Dates.short_time(at)
      )

  defp status(_), do: gettext("Recovery copies are saved automatically")
end
