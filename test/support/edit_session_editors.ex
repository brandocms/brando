defmodule Brando.EditSessionEditors do
  @moduledoc """
  What two editors in one entry's edit session do, through real LiveViews
  (`Brando.LiveCase`): type in a block's text, read it back, and wait for
  the other editor to catch up.
  """

  import Brando.LiveCase, only: [cid_of: 2]
  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  alias Brando.EditSession
  alias Brando.Pages.Page
  alias Brando.Repo
  alias Brando.Test.ScopedEnv

  @text ["entry_block", "block", "refs", "0", "data", "data", "text"]

  @doc """
  `calls` reach the edit session of `entry` in this order, though none has
  been answered.
  """
  def in_order(entry, calls) do
    pid = entry |> EditSession.ref_for() |> EditSession.whereis()
    :sys.suspend(pid)

    tasks =
      for call <- calls do
        waiting = edits(pid)
        task = Task.async(call)

        await(fn ->
          answer_questions(pid)
          edits(pid) > waiting
        end)

        task
      end

    :sys.resume(pid)
    Task.await_many(tasks)
  end

  # What a page sends ahead of an edit, as the saved parts of a block, isn't it yet
  defp edits(pid) do
    {:messages, messages} = Process.info(pid, :messages)
    Enum.count(messages, &edit?/1)
  end

  defp edit?({:"$gen_cast", request}) when is_tuple(request), do: elem(request, 0) == :op
  defp edit?({:"$gen_call", _from, {:text, _page, request}}), do: is_tuple(request)
  defp edit?({:"$gen_call", _from, request}) when is_tuple(request), do: elem(request, 0) == :late
  defp edit?(_message), do: false

  # A page can have something to ask before its edit, and waits for the answer: what there
  # is on offer, the last thing it does as it opens, or whether its editor may still be
  # there, as it does when a test that runs beside this one changes anybody's rights
  defp answer_questions(pid) do
    :sys.replace_state(pid, fn session ->
      {:messages, messages} = Process.info(self(), :messages)
      asked = for {:"$gen_call", from, _request} = message <- messages, not edit?(message), do: from
      Enum.reduce(asked, session, &answer_question/2)
    end)
  end

  defp answer_question(from, session) do
    receive do
      {:"$gen_call", ^from, request} ->
        case EditSession.handle_call(request, from, session) do
          {:reply, reply, session} -> tap(session, fn _ -> GenServer.reply(from, reply) end)
          {:noreply, session} -> session
        end
    end
  end

  @doc """
  Runs `fun` with `ms` as the time the test's forms wait for a session that
  doesn't answer. One that does has that long too.
  """
  def with_call_timeout(ms, fun) do
    settings = Application.get_env(:brando, EditSession)
    :ok = ScopedEnv.put(EditSession, Keyword.put(settings, :call_timeout, ms))
    fun.()
  after
    ScopedEnv.delete(self(), EditSession)
  end

  @doc "The values of the entry's fields in the session, their versions, and what has been seen of its saves."
  def snapshot(session) do
    %{text: text, text_save: seen} = :sys.get_state(session)
    {Brando.EditSession.Text.values(text), Brando.EditSession.Text.versions(text), seen}
  end

  @doc "The text ref's path in a block form's params."
  def text_path, do: @text

  @doc "The page's saved entry blocks, read fresh."
  def rows(page) do
    Page
    |> Repo.get!(page.id)
    |> Repo.preload(Brando.Content.BlockPreloads.for_schema(Page), force: true)
    |> Map.get(:entry_blocks)
  end

  @doc """
  A keystroke in a block's text, as the browser sends it: the whole block
  form with the one value changed, targeted at it.
  """
  def type(view, uid, text), do: set(view, uid, @text, text)

  @doc """
  A change to one field of a block's form (`path` as the form names it,
  e.g. `["entry_block", "block", "table_rows", "0", "vars", "0", "value"]`),
  sent as the browser sends it, and on its way to the session when this returns.
  `stamp` says which input of its page it is.
  """
  def set(view, uid, path, value, stamp \\ nil) do
    selector = "#entry_block_form-#{uid}"

    params =
      view
      |> render()
      |> Brando.LiveCase.form_params(selector)
      |> put_in(path, value)
      |> Map.put("_target", path)

    params = if stamp, do: Map.put(params, "__entry_operation", stamp), else: params
    view |> element(selector) |> render_change(params)
    Brando.LiveCase.settle(view)
  end

  @doc """
  Counts how often each block in `view` is given its form again. Call what it gives for
  the numbers so far, and to stop.
  """
  def count_drawn(view) do
    {id, test, pid} = {make_ref(), self(), view.pid}

    sent = fn _event, _measurements, %{assigns_sockets: updates}, _config ->
      for {%{event: "replace_form"}, socket} <- updates, self() == pid, do: send(test, {id, socket.assigns.uid})
    end

    :telemetry.attach(id, [:phoenix, :live_component, :update, :start], sent, nil)

    fn ->
      :telemetry.detach(id)
      Enum.frequencies(drawn(id))
    end
  end

  defp drawn(id) do
    receive do
      {^id, uid} -> [uid | drawn(id)]
    after
      0 -> []
    end
  end

  @doc "Types `text` at the start of a block's shared text, whose input the form has at `path`."
  def type_shared(view, form, path, text) do
    typed = shared_edit(view, form, path, text)
    view |> with_target(cid_of(view, form)) |> render_hook("shared_text", typed)
    assert_reply(view, %{ok: true})
  end

  @doc "What `type_shared/4` sends, once the field is bound."
  def shared_edit(view, form, path, text) do
    view |> with_target(cid_of(view, form)) |> render_hook("shared_text", %{path: path, bind: true})
    assert_reply(view, %{name: name, snapshot: snapshot})
    doc = Yex.Doc.new()
    :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
    vector = Yex.encode_state_vector!(doc)
    Yex.Text.insert(Yex.Doc.get_text(doc, name), 0, text)
    %{"path" => path, "name" => name, "update" => doc |> Yex.encode_state_as_update!(vector) |> Base.encode64()}
  end

  @doc "The text a view shows in a block."
  def shown_text(view, uid),
    do: view |> render() |> Brando.LiveCase.form_params("#entry_block_form-#{uid}") |> get_in(@text)

  @doc """
  Takes the row at `index` out of a block's table. Remove posts the form with its
  own name and value added, as its `JS.dispatch("change")` does.
  """
  def remove_row(view, uid, index) do
    selector = "#entry_block_form-#{uid}"
    html = render(view)

    [{_, attrs, _}] =
      html |> Floki.parse_document!() |> Floki.find(~s(#{selector} .table-row[data-id="#{index}"] .subform-delete))

    attrs = Map.new(attrs)
    path = attrs["name"] |> String.trim_trailing("[]") |> Plug.Conn.Query.decode() |> key_path()

    params =
      html
      |> Brando.LiveCase.form_params(selector)
      |> update_in(path, &(List.wrap(&1) ++ [attrs["value"]]))
      |> Map.put("_target", path)

    view |> element(selector) |> render_change(params)
    Brando.LiveCase.settle(view)
  end

  defp key_path(map) when map == %{}, do: []
  defp key_path(map) when is_map(map), do: map |> Enum.at(0) |> then(fn {k, v} -> [k | key_path(v)] end)
  defp key_path(_), do: []

  @doc """
  Whether a view shows the block from its saved row: the block's form
  carries the row's id. A block another editor's save wrote has it once
  that save's rebase reached this view's block field, which then also asked
  its form to collect again: any event sent to the view after this holds
  is handled after that.

  The session's state (`Brando.EditSession.fetch/3`) moves on before the
  rebase reaches the views, so it cannot tell when a view can act on it.
  """
  def shows_saved?(view, uid) do
    id =
      view
      |> render()
      |> Brando.LiveCase.form_params("#entry_block_form-#{uid}")
      |> get_in(["entry_block", "block", "id"])

    id not in [nil, ""]
  end

  @doc "Waits for `fun` to hold, polling every 20 ms, as long as an `assert_receive` waits."
  def await(fun, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end
end
