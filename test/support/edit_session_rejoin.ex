defmodule Brando.EditSessionRejoin do
  @moduledoc """
  Crash an entry's edit session and bring its editors back the way
  production does, through real LiveViews (`Brando.LiveCase`).

  A rejoin test must take the path production takes: each editor's
  BlockField handles the session's `:DOWN` and joins again with the rows it
  loaded and what it holds (`BlockField.rejoin_session/1`). A test that calls
  `Brando.EditSession.join/4` with state it built (fresh rows as the base, a
  held state the editor never had) can stay green while that path is broken.

      page = rows_page!(user)
      a = open(conn, page)
      b = open(other_conn, page)
      hold(b)                    # B handles the :DOWN late
      kill_session(page)         # A rejoins at once and seeds the new session
      await_joined(a, page)
      release(b)                 # B rejoins now, with what it held
      await_joined(b, page)

  * `rows_page!/1` — a page with one block holding table rows, a gallery
    ref and a var, the lists a rejoin merges by row.
  * `hold/1`, `release/1` — keep a LiveView from handling messages, so it
    handles the session's `:DOWN` (or anything else) late.
  * `hold_session/1` — keep the session from handling messages: ops the
    editors cast meanwhile stay unconfirmed, and are lost with it when
    `kill_session/1` follows.
  * `before_it_writes/4`, `after_answer/3` — have somebody else's change come between what
    an editor's page compares and what it writes.
  * `kill_session/1` — kill the session as a crash would; returns once the
    process is gone.
  * `await_joined/2` — wait until a LiveView's block field has joined the
    entry's current session.
  * `shut_out/2`, `let_in/1` — kill a session, and refuse every join until its
    editors are let in again, as when it can't be started. `keep_out/1` refuses
    without killing one.
  * `shown_rows/3` — the ids of a block's rows (`"table_rows"`, `"refs"`,
    `"vars"`) a LiveView's form shows.
  """

  import ExUnit.Assertions, only: [assert_receive: 1, flunk: 1]
  import Phoenix.LiveViewTest, only: [render: 1]

  alias Brando.Content.Block
  alias Brando.EditSession
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Repo
  alias BrandoAdmin.Components.Form.BlockField

  @doc """
  A page with one module block holding two table rows (a `cell` var each),
  a `gallery` ref with two images and a `heading` var. Returns `%{page:,
  uid:}`, `uid` being the block's.
  """
  def rows_page!(user) do
    uid = fn -> Brando.Utils.generate_uid() end
    template = Repo.insert!(%Brando.Content.TableTemplate{uid: uid.(), name: "Rows"})

    Repo.insert!(%Brando.Content.Var{
      type: :string,
      key: "cell",
      label: %{"en" => "Cell"},
      table_template_id: template.id
    })

    {:ok, module} =
      Brando.Content.create_module(
        Factory.params_for(:module,
          name: %{"en" => "Rows"},
          namespace: %{"en" => "Content"},
          help_text: %{"en" => "Rows"},
          code: "<div>{{ heading }}{% ref refs.gallery %}</div>",
          refs: [%{name: "gallery", uid: uid.(), data: %{type: "gallery", data: %{}}}],
          vars: [%{type: "string", key: "heading", label: "Heading", value: "Heading"}],
          table_template_id: template.id
        ),
        user
      )

    gallery =
      Repo.insert!(%Brando.Galleries.Gallery{
        gallery_objects:
          for n <- 0..1 do
            %Brando.Galleries.GalleryObject{image_id: Factory.insert(:image, creator_id: user.id).id, sequence: n}
          end
      })

    cell = fn text -> %{"type" => "string", "key" => "cell", "label" => "Cell", "value" => text} end
    page = Factory.insert(:page, creator: user, title: "Rows", uri: "rows-#{System.unique_integer([:positive])}")

    block =
      %Block{}
      |> Block.recursive_block_changeset(
        %{
          "uid" => uid.(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Page.Blocks),
          "refs" => [
            %{
              "uid" => uid.(),
              "name" => "gallery",
              "gallery_id" => gallery.id,
              "data" => %{"type" => "gallery", "data" => %{}}
            }
          ],
          "vars" => [%{"type" => "string", "key" => "heading", "label" => "Heading", "value" => "Heading"}],
          "table_rows" => [%{"vars" => [cell.("First")]}, %{"vars" => [cell.("Second")]}]
        },
        user
      )
      |> Repo.insert!()

    Repo.insert!(%Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    %{page: page, uid: block.uid}
  end

  @doc "Keep `view` from handling messages until `release/1`."
  def hold(view), do: :sys.suspend(view.pid)

  @doc "Let `view` handle what reached it while it was held."
  def release(view), do: :sys.resume(view.pid)

  @doc """
  Has `first`, somebody else's change, reach the entry's session before what `view`
  writes to it in `then`, without having heard of the other.
  """
  def before_it_writes(view, entry, first, then) do
    session = session(entry)
    :sys.suspend(session)
    first.()
    await_written(session, &(&1 != view.pid))
    writing = Task.async(then)
    await_written(session, &(&1 == view.pid))
    :sys.resume(session)
    Task.await(writing)
  end

  defp await_written(session, by?, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 5)) do
    {:messages, messages} = Process.info(session, :messages)

    written? =
      Enum.any?(messages, fn
        {:"$gen_cast", {:op, pid, _, _, _, _}} -> by?.(pid)
        {:"$gen_call", {pid, _}, _} -> by?.(pid)
        _ -> false
      end)

    cond do
      written? -> :ok
      tries == 0 -> flunk("it wrote nothing")
      true -> Process.sleep(5) && await_written(session, by?, tries - 1)
    end
  end

  @doc """
  Has the test process, which has joined it, make `request` of `session` right after
  that has answered a call like `call?` says.
  """
  def after_answer(session, call?, request) do
    message =
      case request do
        {:text, _} -> {:"$gen_call", {self(), make_ref()}, Tuple.insert_at(request, 1, self())}
        {:op, field, op} -> {:"$gen_cast", {:op, self(), field, op, 1, nil}}
      end

    :sys.install(
      session,
      {fn
         :waits, {:in, {:"$gen_call", _from, request}}, _state ->
           if call?.(request) do
             send(self(), message)
             :done
           else
             :waits
           end

         waits, _event, _state ->
           waits
       end, :waits}
    )
  end

  @doc """
  Has the test process, which has joined it, make the `n`th `{:op, field, op}` that `op`
  gives of `session` right after each call like `call?` says, for a colleague who never rests.
  """
  def every_time(session, call?, op) do
    me = self()

    :sys.install(
      session,
      {fn
         n, {:in, {:"$gen_call", _from, request}}, _state ->
           if call?.(request) do
             {:op, field, op} = op.(n)
             send(self(), {:"$gen_cast", {:op, me, field, op, n, nil}})
             n + 1
           else
             n
           end

         n, _event, _state ->
           n
       end, 1}
    )
  end

  @doc "Keep the entry's session from handling messages until it is killed."
  def hold_session(entry), do: entry |> session() |> :sys.suspend()

  @doc """
  Kill the entry's session as a crash would. The editors' block fields get
  `:DOWN` and rejoin (`await_joined/2`). Returns the killed process.
  """
  def kill_session(entry) do
    pid = session(entry) || flunk("the entry has no edit session")
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    pid
  end

  defmodule Refusing do
    @moduledoc false
    use GenServer

    def init(state), do: {:ok, state}
    def handle_call(_request, _from, state), do: {:reply, {:error, :refused}, state}
    def handle_cast(_request, state), do: {:noreply, state}
    def handle_info(_message, state), do: {:noreply, state}
  end

  @doc """
  Kill the session with `ref`. What stands in its place refuses `views`, and anybody
  else, until `let_in/1`.
  """
  def shut_out(%{key: key} = ref, views) do
    Enum.each(views, &hold/1)
    pid = EditSession.whereis(ref) || flunk("nobody has this edit session")
    down = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^down, :process, ^pid, _reason}
    refusing = refuse({:via, Registry, {EditSession.Registry, key}})
    Enum.each(views, &release/1)
    refusing
  end

  # The registry can still name the one that was killed
  defp refuse(name, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    case GenServer.start(Refusing, nil, name: name) do
      {:ok, pid} -> pid
      _ when tries == 0 -> flunk("the edit session's name was never free")
      _ -> Process.sleep(20) && refuse(name, tries - 1)
    end
  end

  @doc """
  Refuse everybody who comes to the session with `ref`, whether there is one or not,
  until `let_in/1`. Those who are in it go on.
  """
  def keep_out(%{key: key} = ref) do
    session = EditSession.whereis(ref)
    if session, do: in_session(session, fn -> Registry.unregister(EditSession.Registry, key) end)
    {refuse({:via, Registry, {EditSession.Registry, key}}), session, key}
  end

  def let_in({refusing, nil, _key}), do: let_in(refusing)

  def let_in({refusing, session, key}) do
    let_in(refusing)
    in_session(session, fn -> {:ok, _} = Registry.register(EditSession.Registry, key, nil) end)
  end

  def let_in(refusing), do: GenServer.stop(refusing)

  defp in_session(session, fun), do: :sys.replace_state(session, &tap(&1, fn _state -> fun.() end))

  @doc """
  Wait until `view`'s block field has joined the entry's current session,
  which only `BlockField.rejoin_session/1` (or a fresh mount) does.
  """
  def await_joined(view, entry, tries \\ div(ExUnit.configuration()[:assert_receive_timeout], 20)) do
    pid = session(entry)

    cond do
      pid && joined?(view, :sys.get_state(pid).clients[view.pid]) -> pid
      tries == 0 -> flunk("the editor never joined the entry's edit session")
      true -> Process.sleep(20) && await_joined(view, entry, tries - 1)
    end
  end

  # A form joins before its block fields do, and another editor's can come in between
  defp joined?(_view, nil), do: false

  defp joined?(view, %{fields: joined}) do
    {components, _ids, _next} = :sys.get_state(view.pid).components
    Enum.all?(for({_cid, {BlockField, _id, assigns, _, _}} <- components, do: assigns.block_field), &(&1 in joined))
  end

  @doc """
  The ids of the rows of block `uid` a LiveView's form shows, in order, for
  `relation` (`"table_rows"`, `"refs"` or `"vars"`).
  """
  def shown_rows(view, uid, relation) do
    view
    |> render()
    |> Brando.LiveCase.form_params("#entry_block_form-#{uid}")
    |> get_in(["entry_block", "block", relation])
    |> Kernel.||(%{})
    |> Enum.sort_by(fn {index, _row} -> String.to_integer(index) end)
    |> Enum.map(fn {_index, row} -> row["id"] end)
  end

  defp session(%{__struct__: schema, id: id} = entry),
    do: EditSession.whereis(EditSession.ref(schema, id, Map.get(entry, :language)))
end
