defmodule Brando.LiveCase do
  @moduledoc """
  Test case for tests that mount a real admin LiveView with
  `Phoenix.LiveViewTest.live/2`.

  A form test that drives components through `update/2` and `handle_event/3`
  directly cannot observe the parts of a form that only exist once a LiveView
  process is alive: reconnect and recovery, `push_event` payloads, and what
  survives the process dying. This harness can.

  Three pieces have to line up for `live/2` to work here, and all three are set
  up outside this module:

    * `BrandoIntegrationWeb.Endpoint` plugs `BrandoIntegrationWeb.Router`
      (`test/test_helper.exs`)
    * the endpoint carries a `:live_view` signing salt (`config/test.exs`)
    * the admin routes sit behind `{BrandoAdmin.UserAuth, :ensure_authenticated}`,
      so the conn needs a logged-in user — `setup` below does that.

  A form's page is without the views nested in every page of the admin, which take
  most of a test's time (`Brando.Test.AdminPage`). The tag `admin_views: true`
  puts them there.

  The LiveView process sees the test's data without a shared sandbox:
  `Phoenix.LiveViewTest.live/2` puts the test in its `$callers`, and the
  sandbox finds the connection's owner there, as it does for the Tasks the
  view starts. So a module can be `async: true` (`Brando.ConnCase.setup_sandbox/1`
  then checks out a connection of its own), unless it changes what other
  tests read: application environment other than the two keys
  `put_test_env/2` sets for one test, a cache, a schema with a fixed name.
  A synchronous module shares its sandbox, which a process outside the test's
  `$callers` (one in the application's supervision tree) needs.

  ## Killing the LiveView

  `kill_live/1` takes a view down the way a deploy or a crash would, and waits
  for the exit rather than sleeping on it. Use it with
  `Phoenix.LiveViewTest.live/2` again to model a reconnect: LiveView's own form
  recovery replays the DOM params against a changeset freshly loaded from the
  database, so anything the editor held only in changeset `changes` or in
  component assigns is gone by design. What survives a reconnect and what does
  not is exactly what these tests assert.
  """

  use ExUnit.CaseTemplate

  import Phoenix.ConnTest, only: [get: 2]

  alias Brando.Test.AdminPage

  require Phoenix.LiveViewTest

  @endpoint BrandoIntegrationWeb.Endpoint

  using do
    quote do
      import Brando.LiveCase
      # Extracted to the toolkit projects use; `use Brando.Test` imports the rest.
      import Brando.Test, only: [log_in_user: 2, await_selector: 2, await_selector: 3]
      import Brando.Test.Support
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest, except: [find_live_child: 2, live_children: 1]
      import Plug.Conn
      import RouterHelper

      alias Brando.Factory
      alias BrandoIntegration.Repo

      @endpoint BrandoIntegrationWeb.Endpoint
    end
  end

  setup tags do
    Brando.ConnCase.setup_sandbox(tags)
    # Runs before the sandbox owner stops (on_exit callbacks run last-first);
    # `setup_sandbox/1` waits for a synchronous test that joined presence
    if tags[:async], do: ExUnit.Callbacks.on_exit(&await_presence_idle/0)
    unless tags[:admin_views], do: Brando.Test.Support.put_test_env(:form_page_alone, true)

    # `config` has to be present: `UserAuth.log_in_user/3` reads
    # `user.config.content_language` on the way in, and the factory leaves the
    # embed nil.
    user =
      Brando.Factory.insert(:random_user,
        role: :superuser,
        config: %Brando.Users.UserConfig{}
      )

    # On the endpoint's host, as an admin's browser is: with `tenancy_mode:
    # :multi` the admin answers there only, and a test may switch the mode
    # after this login (`BrandoAdmin.AdminHost`)
    {:ok, conn: Brando.Test.log_in_user(Brando.Test.Support.admin_conn(), user), current_user: user}
  end

  @doc """
  Waits, up to the configured assert limit, until the presence tracker has
  handled the exit of every process it tracked that is gone, and has no
  lookup running.

  A LiveView that closes with the test leaves presence, and presence looks
  the user up in the database in a task. Should that task still run when the
  test's sandbox owner stops, the lookup fails on the closed connection and
  logs an error (`BrandoAdmin.Presence.users/1`), or reads the next test's
  sandbox.

  On exit the views are gone before this runs: ExUnit stops the test's
  supervisor, which `live/2` starts them under, before the `on_exit`
  callbacks.
  """
  def await_presence_idle(
        deadline \\ System.monotonic_time(:millisecond) + ExUnit.configuration()[:assert_receive_timeout]
      ) do
    await_tracker(deadline)
  catch
    # The tracker stopped or restarted under the wait (a test that crashes it
    # on purpose): nothing of it is left to wait for
    :exit, _reason -> :ok
  end

  # A tracked process that is dead, or exiting (killed by the test), is a
  # leave on its way. Its monitor's `:DOWN` comes once it has sent the
  # tracker its exit, and the call after that returns once the tracker has
  # handled it, and started the lookup. A lookup is waited out by its task's
  # exit. The table is read before the call: read after it, a leave handled
  # in between would be missed. The tracker is looked up on every pass: one
  # that restarted has another table.
  defp await_tracker(deadline) do
    with shard when is_pid(shard) <- Process.whereis(:"Elixir.BrandoIntegration.Presence_shard0"),
         %{presences: %{pids: tracked}} = :sys.get_state(shard),
         {:ok, gone} <- gone(tracked),
         left = deadline - System.monotonic_time(:millisecond),
         true <- left > 0 and Enum.all?(gone, &await_exit(&1, left)) do
      await_lookup(:sys.get_state(shard), gone, left, deadline)
    else
      _stopped_or_out_of_time -> :ok
    end
  end

  # A lookup running: once its task is done, look again
  defp await_lookup(%{tracker_state: %{current_task: {_ref, %Task{pid: task}}}}, _gone, left, deadline) do
    if await_exit(task, left), do: await_tracker(deadline), else: :ok
  end

  # None running, but leaves were on their way: look again
  defp await_lookup(%{tracker_state: %{current_task: nil}}, [_ | _], _left, deadline), do: await_tracker(deadline)
  defp await_lookup(_idle, _gone, _left, _deadline), do: :ok

  # The tracked processes that are no longer alive; :error when the table
  # went with its tracker
  defp gone(tracked) do
    {:ok, for({pid, _topic, _key} <- :ets.tab2list(tracked), not Process.alive?(pid), uniq: true, do: pid)}
  rescue
    ArgumentError -> :error
  end

  # Whether `pid` exited within `left` ms
  defp await_exit(pid, left) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> true
    after
      left ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  @doc """
  Kills a mounted LiveView the way a crash or a deploy would, and blocks until
  both the process and its client proxy are gone.

  Deliberately not `:normal` — a normal exit is not what the recovery path is
  written for, and it would let the caller assert against a process that is
  still shutting down.

  The proxy is awaited unconditionally, for **any** view. As of
  **phoenix_live_view 1.2.16**, `client_proxy.ex`'s `put_view/3` (`:846`)
  monitors every view it registers and keys them all in one `state.pids` map;
  children reach that same function through
  `recursive_detect_added_or_removed_children/4`; and the
  `handle_info({:DOWN, …}, state)` clause (`:542`) stops the proxy for any pid
  `fetch_view_by_pid/2` (`:909`) finds in that map. No root/child distinction
  exists anywhere on that path. A proxy that does not deliver its exit is a
  hang, and is flunked rather than waited out.

  Those citations are **function heads**, not interior lines, and deliberately
  so. A line number inside a function body moves the moment anything is
  inserted above it, whereas a head moves only when the function does. Every
  interior line this argument has cited has been wrong at least once — three of
  five were wrong simultaneously, including one introduced by the pass that was
  re-verifying them.

  There is no `:root | :child` role argument, because the runtime draws no such
  distinction — `put_view/3` treats every view alike, and killing a real sticky
  child stops the **root's** proxy. `form_recovery_test.exs`'s "killing a real
  child view stops the root's proxy" is what establishes that, against a live
  child rather than a stub, which is the only fixture that can settle it.

  The version is pinned so a dependency bump surfaces here as a prompt to
  re-read `client_proxy.ex`, rather than as prose nobody rechecks;
  `form_recovery_test.exs` asserts it. Be clear about what that buys:
  **the pin catches drift, not authorship.** A citation that is wrong the day
  it is written stays wrong at the pinned version, and the assertion passes the
  whole time, even through a pass whose entire job is re-verifying it. Treat
  the pin as a reason to re-read on a bump, never as evidence that anyone read
  correctly the first time.

  Each exit gets `within:` ms (5 s by default) before it counts as a hang:
  both usually arrive within milliseconds, but a loaded CI runner missed a
  500 ms deadline (PR #3290). A hung process fails all the same.

  The edit sessions the page was alone in have ended by then too. They store its
  editor's work first, and outlive the page by that much: a page that opens the
  entry before they are done has the work in its form, as after a reload, and is
  offered none of it. For such a reload a test gives the session a grace period
  (`grace_ms`), or has a colleague's page in it.
  """
  def kill_live(view, opts \\ []) do
    within = Keyword.get(opts, :within, 5_000)
    pid = view.pid
    {_ref, _topic, proxy_pid} = view.proxy
    ref = Process.monitor(pid)

    # `live/2` links the test process to the client proxy, which in turn dies
    # with the LiveView. Without trapping, killing the view kills the test.
    #
    # The flag is captured and restored rather than just set: leaving it on
    # changes how every *later* line in the same test process reacts to a
    # crash, so a test could pass against a LiveView that died on it. Capture
    # /restore composes across *repeated* calls — a second `kill_live/1` sees
    # `prior_trap?` as `true` and hands the flag back on.
    #
    # `after`, not a trailing line, because both waits below can `flunk` and a
    # flunk raises. A test that deliberately catches one would otherwise carry
    # on with the flag still set.
    prior_trap? = Process.flag(:trap_exit, true)

    try do
      # Suspended first, so the kill lands between two callbacks and never in
      # the middle of a query. The view runs its queries on the test's sandbox
      # connection: killed while it holds that connection, the connection is
      # dropped, and the test's own next query exits with "client … exited"
      # (seen in CI on "preview recovery keeps unsaved input").
      suspend(pid, within)
      sessions = for session <- ending_with(pid), do: {session, Process.monitor(session)}
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        within -> flunk("LiveView #{inspect(pid)} did not exit within #{within}ms")
      end

      await_proxy_exit(proxy_pid, within)
      for {session, ref} <- sessions, do: await_session_end(session, ref, within)
      :ok
    after
      Process.flag(:trap_exit, prior_trap?)
    end
  end

  # The edit sessions that end with `pid`: they watch those who are in them
  defp ending_with(pid) do
    watching = with {:monitored_by, watching} <- Process.info(pid, :monitored_by), do: watching

    for watcher <- List.wrap(watching),
        is_pid(watcher),
        {:dictionary, dictionary} <- [Process.info(watcher, :dictionary)],
        match?({Brando.EditSession, _init, _arity}, dictionary[:"$initial_call"]),
        match?(%{clients: %{^pid => _} = clients, grace_ms: 0} when map_size(clients) == 1, :sys.get_state(watcher)),
        do: watcher
  end

  defp await_session_end(session, ref, within) do
    receive do
      {:DOWN, ^ref, :process, ^session, _reason} -> :ok
    after
      within -> flunk("the edit session #{inspect(session)} did not end within #{within}ms")
    end
  end

  # A view that is already gone, or dies before it answers, needs no suspending
  defp suspend(pid, within) do
    :sys.suspend(pid, within)
  catch
    :exit, _reason -> :ok
  end

  # Receives the exit of the one process `live/2` linked us to, and nothing
  # else. The pin on `proxy_pid` is the point: any other `{:EXIT, _, _}` stays
  # in the mailbox **deliberately**, because it belongs to the test and the
  # test should be able to see it. A blanket drain here would let a test carry
  # on past a crash it never observed.
  #
  # The kill stops the proxy (phoenix_live_view **1.2.16**, `client_proxy.ex`'s
  # `handle_info({:DOWN, …}, state)` clause at `:542`), so the exit is expected
  # and arrives in single-digit ms. Not arriving means the proxy is hung, which
  # is a failure.
  defp await_proxy_exit(proxy_pid, within) do
    receive do
      {:EXIT, ^proxy_pid, _reason} -> :ok
    after
      within -> flunk("client proxy #{inspect(proxy_pid)} did not exit within #{within}ms")
    end
  end

  @doc """
  Clicks `element` `times` times back to back, as a quick double click that
  reaches the server before it has answered the first: the LiveView is
  suspended while the clicks are queued, so it handles them one after the
  other, ahead of anything the first one causes (a `send_update/2` to the
  form). The clicks carry what the element's `phx-click` push carries. Then
  waits for everything they caused, see `settle/1`.

  A plain `render_click/1` cannot do this: it waits for the reply, and by then
  the first click's `send_update/2` is ahead of the second click.
  """
  def queue_clicks(view, element, times \\ 2) do
    [push] =
      element
      |> Phoenix.LiveViewTest.render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("phx-click")

    [["push", %{"event" => event, "target" => cid} = push]] = Jason.decode!(push)
    value = Map.get(push, "value", %{})

    messages =
      for i <- 1..times do
        %Phoenix.Socket.Message{
          topic: "lv:" <> view.id,
          event: "event",
          ref: "queued-#{System.unique_integer([:positive])}-#{i}",
          payload: %{"type" => "click", "event" => event, "value" => value, "cid" => cid}
        }
      end

    :sys.suspend(view.pid)
    Enum.each(messages, &send(view.pid, &1))
    :sys.resume(view.pid)
    settle(view)
  end

  @doc """
  Queues a validation and the next event before the view can patch its
  inputs. As with `queue_clicks/3`, LiveViewTest would normally wait for a
  reply in between. The callback can queue a click or send an update.
  """
  def queue_validation_then(view, [singular | _] = path, value, next) do
    cid = cid_of(view, "##{singular}_form-el")

    params =
      view
      |> Phoenix.LiveViewTest.render()
      |> form_params("##{singular}_form_form")
      |> put_in(path, value)
      |> Map.put("_target", path)
      |> Plug.Conn.Query.encode()

    queue_events(view, fn push ->
      push.(cid, "form", "validate", params)
      next.(fn target, event, payload -> push.(target, "click", event, payload) end)
    end)
  end

  @doc "Queues events before the view can handle the first, then resumes it and waits for the updates."
  def queue_events(view, events) do
    queue_last_events(view, events)
    settle(view)
  end

  @doc "The same for events that end the view, which has no updates to wait for."
  def queue_last_events(view, events) do
    push = fn cid, type, event, value ->
      send(view.pid, %Phoenix.Socket.Message{
        topic: "lv:" <> view.id,
        event: "event",
        # The test client has no pending request for these messages. With
        # no ref, LiveView pushes each diff instead of replying to nobody.
        ref: nil,
        payload: %{"type" => type, "event" => event, "value" => value, "cid" => cid}
      })
    end

    :sys.suspend(view.pid)

    try do
      events.(push)
    after
      :sys.resume(view.pid)
    end
  end

  @doc """
  Takes `view`, and the views in it such as the navigation, off the topic every
  permission change is told on. Another test's at the same time would have them
  check their own rights, and one that has lost them ends, and the page with it,
  before the test has seen what it tests of losing them.
  """
  def deaf_to_permissions(view) do
    :sys.replace_state(view.pid, fn state ->
      :ok = Phoenix.PubSub.unsubscribe(Brando.pubsub(), "brando:authorization")
      state
    end)

    for child <- Phoenix.LiveViewTest.live_children(view), do: deaf_to_permissions(child)
    view
  end

  @doc """
  Waits until the LiveView has handled the events in its mailbox and the
  updates they sent itself, and the client proxy has their diffs; returns the
  rendered view.

  A render syncs with a ping that queues behind the events. The
  `send_update/2`s those events send queue behind that ping, so one render is
  not enough: it can come back before the form has applied them. They are all
  in the mailbox before the first ping returns, so a second render, whose ping
  queues behind them, sees their result.
  """
  def settle(view) do
    Phoenix.LiveViewTest.render(view)
    Phoenix.LiveViewTest.render(view)
  end

  @doc """
  Leaves `view` and the views in it without the news that somebody's authority
  changed, for a test that then takes something from the view's account and
  sends it an event. Any user or group a test writes is announced to every open
  page, those of the tests beside it too, and a page whose account has less by
  then than when it opened ends before the event.
  """
  def ignore_authority_news(view) do
    for %{pid: pid} <- [view | Phoenix.LiveViewTest.live_children(view)],
        do: :sys.replace_state(pid, &tap(&1, fn _ -> leave_authority_news() end))

    :ok
  end

  # In the page's process, with what came while it was on its way here
  defp leave_authority_news do
    Phoenix.PubSub.unsubscribe(Brando.pubsub(), "brando:authorization")
    drop_authority_news()
  end

  defp drop_authority_news do
    receive do
      {:authorization_changed, _} -> drop_authority_news()
    after
      0 -> :ok
    end
  end

  @doc """
  Takes the component of the block `uid` out of `view`, and those of the
  blocks in it, as if they had never been mounted: a `send_update/2` to one
  finds nothing. The rendered page still has its markup. A parent that renders
  it again mounts it anew.
  """
  def unmount_block(view, uid), do: unmount(view, &(block_uid(&1) == uid or String.contains?(&1, "-#{uid}-child-")))

  @doc "`unmount_block/2` for each block in the block `uid`, which stays."
  def unmount_children(view, uid), do: unmount(view, &String.contains?(&1, "-#{uid}-child-"))

  defp unmount(view, unmount?) do
    :sys.replace_state(view.pid, fn %{components: {cids, ids, uuids}} = state ->
      {gone, kept} = Map.split_with(ids[BrandoAdmin.Components.Form.Block], fn {id, _cid} -> unmount?.(id) end)
      ExUnit.Assertions.assert(gone != %{}, "no such block is mounted")
      ids = Map.put(ids, BrandoAdmin.Components.Form.Block, kept)
      %{state | components: {Map.drop(cids, Map.values(gone)), ids, uuids}}
    end)

    :ok
  end

  @doc "The assigns of the mounted block `uid`."
  def block_assigns(view, uid) do
    {_cid, {_module, _id, assigns, _private, _prints}} = mounted_block(:sys.get_state(view.pid), uid)
    assigns
  end

  @doc "Changes the assigns of the mounted block `uid` with `fun`, behind its back."
  def update_block(view, uid, fun) do
    :sys.replace_state(view.pid, fn state ->
      {cid, component} = mounted_block(state, uid)
      {cids, ids, uuids} = state.components
      %{state | components: {Map.put(cids, cid, put_elem(component, 2, fun.(elem(component, 2)))), ids, uuids}}
    end)

    :ok
  end

  defp mounted_block(%{components: {cids, _ids, _uuids}}, uid) do
    Enum.find(cids, &match?({_cid, {BrandoAdmin.Components.Form.Block, _, %{uid: ^uid}, _, _}}, &1))
  end

  # A root's component is `block-<uid>`, a child's ends in `-child-<uid>`
  defp block_uid(id), do: id |> String.split("-child-") |> List.last() |> String.replace_prefix("block-", "")

  @doc """
  Opens the entry form's preview, Blocks or the `choice:` named, and
  subscribes to its renders: returns the preview's cache key. The cache is
  removed when the test exits, unless `cleanup: false`.
  """
  def open_preview(view, opts \\ []) do
    alias Phoenix.LiveViewTest

    view |> LiveViewTest.element("button[phx-click=toggle_preview_targets]") |> LiveViewTest.render_click()

    view
    |> LiveViewTest.element("button.preview-choice", Keyword.get(opts, :choice, "Blocks"))
    |> LiveViewTest.render_click()

    html = Brando.Test.await_selector(view, "iframe[src*='__livepreview']")
    [key] = Regex.run(~r/__livepreview\?key=([A-Za-z0-9_-]+)/, html, capture: :all_but_first)
    Brando.endpoint().subscribe("live_preview:#{key}")

    if Keyword.get(opts, :cleanup, true),
      do: ExUnit.Callbacks.on_exit(fn -> Brando.LivePreview.cleanup_cache(key) end)

    key
  end

  @doc """
  Runs `fun` and waits until the live preview `key` has rendered again.

  A render that changes nothing on the page (a field the template does not
  show) is not sent to the iframe (`Brando.LivePreview`), so the render is
  seen in the preview's cache instead: `fun` runs with a placeholder there,
  which the render replaces.
  """
  def assert_preview_renders(key, fun, attempts \\ div(ExUnit.configuration()[:assert_receive_timeout], 50)) do
    stale = "<html><body><main>stale</main></body></html>"
    Brando.LivePreview.store_cache(key, stale)
    fun.()
    await_preview_render(key, stale, attempts)
  end

  defp await_preview_render(key, stale, attempts) do
    case Brando.LivePreview.get_cache(key) do
      {:ok, ^stale} when attempts > 0 ->
        Process.sleep(50)
        await_preview_render(key, stale, attempts - 1)

      {:ok, html} ->
        refute html == stale, "the live preview did not render again"
    end
  end

  @doc """
  Mounts an entry form and waits for it to finish rendering, returning
  `{view, html}`.

  An entry with more blocks than `Form.light_block_limit/0` arrives in two
  steps: its fields with the first render, its blocks from
  `start_async(:blocks_load, …)`. `render_async/2` waits for the second.
  """
  defmacro live_form(conn, path, form_id \\ "page_form") do
    # A macro, not a function: `Phoenix.LiveViewTest.live/2` is itself a macro
    # that reads `@endpoint` from the calling module.
    quote do
      {conn, path, form_id} = {unquote(conn), unquote(path), unquote(form_id)}
      {:ok, view, _html} = Phoenix.LiveViewTest.live(conn, path)
      Process.put({Brando.LiveCase, :page, view.pid}, {conn, form_id, path})
      Phoenix.LiveViewTest.render_async(view, 5_000)
      {view, Brando.Test.await_selector(view, "##{form_id}_form input")}
    end
  end

  @doc "`Phoenix.LiveViewTest.find_live_child/2`, which a form's page has none of by default (`Brando.Test.AdminPage`)."
  def find_live_child(view, id) do
    Phoenix.LiveViewTest.find_live_child(view, id) || AdminPage.check!(view)
  end

  @doc "`Phoenix.LiveViewTest.live_children/1`, which a form's page has none of by default (`Brando.Test.AdminPage`)."
  def live_children(view) do
    with [] <- Phoenix.LiveViewTest.live_children(view) do
      AdminPage.check!(view)
      []
    end
  end

  @doc """
  Opens `revision`, by its number, from the revisions drawer of a `live_form/3`. Gives
  the view of its working copy, which is a page of its own. An entry is stored as a
  revision first.
  """
  def open_revision(view, %_{} = entry) do
    user = :sys.get_state(view.pid).socket.assigns.current_user
    {:ok, revision} = Brando.Revisions.create_revision(entry, user, false)
    open_revision(view, revision.revision)
  end

  def open_revision(view, number) do
    in_drawer(view, "select_revision", %{"revision" => number})
    led_on(view)
  end

  @doc """
  Follows `view` to where the server leads its page. The page is asked for what it holds
  first, and says `typed`.
  """
  def led_on(view, typed \\ []) do
    {_conn, form_id, _path} = page(view)
    Phoenix.LiveViewTest.assert_push_event(view, "b:recovery", %{release: true}, 5_000)
    hand_typing(view, form_id, typed)
    follow(view)
  end

  @doc "Pushes an event to the revisions drawer of a `live_form/3`."
  def in_drawer(view, event, params) do
    {_conn, form_id, _path} = page(view)
    drawer = Phoenix.LiveViewTest.with_target(view, cid_of(view, "##{form_id}-revisions-drawer-tab-activity"))
    Phoenix.LiveViewTest.render_hook(drawer, event, params)
  end

  @doc "The view of the page that a `live_form/3` navigates to, with the same form."
  def follow(view) do
    {conn, form_id, _path} = page(view)
    {path, _flash} = Phoenix.LiveViewTest.assert_redirect(view, 5_000)
    {view, _html} = conn |> next_mount() |> live_form(path, form_id)
    settle(view)
    view
  end

  @doc "The address that `view` was opened at, by `live_form/3` or a navigation."
  def opened_at(view), do: view |> page() |> elem(2)

  # A browser tab counts its mounts (`BrandoAdmin.LiveView.Form.Tabs`)
  defp next_mount(%{private: %{live_view_connect_params: %{"brando_tab_seq" => _} = params}} = conn) do
    seq = System.unique_integer([:monotonic, :positive])
    Phoenix.LiveViewTest.put_connect_params(conn, %{params | "brando_tab_seq" => seq})
  end

  defp next_mount(conn), do: conn

  defp page(view), do: Process.get({__MODULE__, :page, view.pid}) || raise("not a live_form/3")

  @doc """
  Events a hook pushes to a component (`pushEventTo`) have no element a test
  can click, so they go through `with_target/2` with the id this finds: that
  of the innermost LiveComponent holding `selector`.
  """
  def cid_of(view, selector) do
    view
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> Enum.map(&component_around/1)
    |> Enum.min_by(&(&1 |> LazyHTML.to_html() |> byte_size()))
    |> LazyHTML.attribute("data-phx-component")
    |> hd()
    |> String.to_integer()
  end

  defp component_around(node) do
    cond do
      Enum.empty?(node) -> raise ArgumentError, "it is in no LiveComponent"
      LazyHTML.attribute(node, "data-phx-component") == [] -> node |> LazyHTML.parent_node() |> component_around()
      true -> node
    end
  end

  @doc """
  Sends one request from the save button. Its client-side dispatch has no
  server click event. A form with blocks asks for a second push with a token.
  """
  def push_save(view, id, options, edit \\ &Function.identity/1) do
    params =
      view
      |> Phoenix.LiveViewTest.render()
      |> form_params("##{id}_form")
      |> edit.()
      |> Plug.Conn.Query.encode()

    view
    |> Phoenix.LiveViewTest.with_target(cid_of(view, "##{id}-el"))
    |> Phoenix.LiveViewTest.render_hook("save_form", Map.put(options, "form", params))
  end

  @doc """
  Serializes a form in `html` the way a browser would, returning nested params.

  This is what makes recovery testable: LiveView's default form recovery
  replays the **DOM** through `phx-change` against a changeset freshly loaded
  from the database. So a value the editor holds only in changeset `changes` or
  in component assigns is not recoverable, and the only way to tell the two
  apart in a test is to serialize the DOM and nothing else.

  Follows the browser rules that matter here: skips disabled inputs, unchecked
  checkboxes and radios, and file inputs (a browser never sends their value).
  """
  def form_params(html, form_selector) when is_binary(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(form_selector)
    |> LazyHTML.query("input, select, textarea")
    |> LazyHTML.to_tree()
    |> params()
  end

  # Already parsed, to read many forms of a long page
  def form_params(document, form_selector) do
    document
    |> Floki.find(form_selector)
    |> Floki.find("input, select, textarea")
    |> params()
  end

  defp params(fields), do: fields |> Enum.flat_map(&serialize_field/1) |> URI.encode_query() |> Plug.Conn.Query.decode()

  defp serialize_field({tag, attrs, children}) do
    attrs = Map.new(attrs)
    name = Map.get(attrs, "name", "")

    if unsubmitted?(attrs, name) do
      []
    else
      field_value(tag, attrs, children, name)
    end
  end

  # A browser sends none of these: unnamed fields, anything disabled, the value
  # of a file input, or a button.
  defp unsubmitted?(attrs, name) do
    name == "" or Map.has_key?(attrs, "disabled") or
      Map.get(attrs, "type") in ["file", "submit", "button", "reset"]
  end

  defp field_value("textarea", _attrs, children, name), do: [{name, Floki.text(children)}]

  defp field_value("select", attrs, children, name),
    do: selected_option(children, name, Map.has_key?(attrs, "multiple"))

  defp field_value(_tag, %{"type" => type} = attrs, _children, name)
       when type in ["checkbox", "radio"] do
    if Map.has_key?(attrs, "checked"), do: [{name, Map.get(attrs, "value", "on")}], else: []
  end

  defp field_value(_tag, attrs, _children, name), do: [{name, Map.get(attrs, "value", "")}]

  # A single-select with no `selected` option is not an empty field: the browser
  # shows the first option and submits *that*. Returning `[]` here made recovery
  # params differ from the ones a real reconnect would send, in the harness
  # written to prove recovery works. A multi-select genuinely submits nothing
  # when nothing is selected, so the fallback is gated on `multiple`.
  defp selected_option(children, name, multiple?) do
    options = Floki.find(children, "option")

    case Enum.find(options, fn {_, attrs, _} -> List.keymember?(attrs, "selected", 0) end) do
      nil when multiple? -> []
      nil -> options |> List.first() |> option_pair(name)
      option -> option_pair(option, name)
    end
  end

  defp option_pair(nil, _name), do: []
  defp option_pair({_, attrs, text}, name), do: [{name, Map.new(attrs)["value"] || Floki.text(text)}]

  @doc """
  `params` with the number the form's hook gives each input
  (`__entry_operation`). Every call is a later input in `view`'s browser.
  """
  def with_operation(params, view) do
    <<stream::binary-size(16), _::binary>> = :crypto.hash(:sha256, :erlang.term_to_binary(view.pid))
    number = System.unique_integer([:positive, :monotonic])
    Map.put(params, "__entry_operation", "#{Ecto.UUID.load!(stream)}:#{number}")
  end

  @doc """
  An input as a page holds it from its editor's first keystroke until it
  hears that it is stored (`assets/src/Presence/unstored.js`), for
  `page_returns/4`: `name` as the form has it.

    * `:in` — the block's uid and field (`{uid, "blocks"}`), for one in a block;
    * `:rows` — the rows it is in: their keys, and in a block their names;
    * `:list` — for a list's order, or a row taken out: `{field, %{order: keys,
      moved: keys}}` or `{field, %{taken: key}}`, and in a block `{field, %{drawn:
      keys}}`, the rows that the value has positions of;
    * `:follows` — the slugs the page made from it, by name;
    * `:was` — what the page showed in it before that, when it says so;
    * `:pushed` — what it has sent from it since without an answer, `{stamp, value}` each;
    * `:stamp` — `"stream:sequence"`, for one that may have arrived before.
  """
  def typed_input(name, value, opts \\ []) do
    {form, field} = opts[:in] || {"main", nil}
    {list, change} = opts[:list] || {nil, %{}}

    change
    |> Map.new(fn {name, keys} -> {to_string(name), keys} end)
    |> Map.merge(%{
      "list" => list,
      "form" => form,
      "field" => field,
      "name" => name,
      "value" => value,
      "rows" => opts[:rows] || [],
      "follows" => opts[:follows] || %{},
      "was" => opts[:was],
      "pushed" => for({stamp, value} <- opts[:pushed] || [], do: [stamp, value]),
      "stamp" => opts[:stamp] || "#{Ecto.UUID.generate()}:#{System.unique_integer([:positive, :monotonic])}",
      "key" => "#{form}:#{name}:#{inspect(opts[:rows])}"
    })
  end

  @doc """
  `typed_input/3` in the entry's form as `html` has it: with the keys of the rows
  the input `name` is in, and the option of a form builder's field, or nil for them
  when one of the rows has none.
  """
  def typed_in_form(html, name, value, opts \\ []) do
    html = Floki.parse_document!(html)

    keys =
      for attribute <- ["data-row-key", "data-option"],
          row <- Floki.find(html, "[#{attribute}]"),
          Floki.find(row, ~s([name="#{name}"])) != [],
          key <- Floki.attribute(row, attribute),
          do: key

    named? = length(keys) == length(Regex.scan(~r/\[\d+\]/, name))
    %{typed_input(name, value, [rows: keys] ++ opts) | "rows" => if(named?, do: keys)}
  end

  @block_row_names ~w(id uid key sync_uid image_id video_id)

  @doc "`typed_input/3` in the form of the block `uid`, as `html` has it: `path` is that of its params."
  def typed_in_block(html, uid, field, [root | _] = path, value, opts \\ []) do
    form = if root == "entry_block", do: "#entry_block_form-#{uid}", else: "#child_block_form-#{uid}"
    params = form_params(html, form)

    rows =
      for {step, index} <- Enum.with_index(path), step =~ ~r/^\d+$/ do
        params
        |> get_in(Enum.take(path, index + 1))
        |> Map.take(@block_row_names)
        |> Map.reject(fn {_, name} -> name == "" end)
      end

    typed_input(root <> Enum.map_join(tl(path), &"[#{&1}]"), value, [in: {uid, field}, rows: rows] ++ opts)
  end

  @doc """
  The page that had the form `id` as in `html` is back, in `view`: LiveView
  sends its form, which names the draft and the new entry it had, and the
  hook sends what it was typing (`typed_input/3`), if anything.
  """
  def page_returns(view, html, id, typed \\ []) do
    form = Phoenix.LiveViewTest.with_target(view, cid_of(view, "##{id}-el"))
    Phoenix.LiveViewTest.render_hook(form, "recover_form", recovery_params(html, "##{id}_form"))
    hand_typing(view, id, typed)
    settle(view)
  end

  @doc """
  The pages that `fun` opens store no drafts, as those of an entry whose key isn't a
  number, or on a site without an environment.
  """
  def storing_nothing(fun) do
    {test, handler, scope} = {self(), make_ref(), Brando.Drafts.scope()}

    :telemetry.attach(
      handler,
      [:phoenix, :live_view, :mount, :start],
      fn _event, _took, _view, _config ->
        if test in Process.get(:"$callers", []),
          do: Process.put({BrandoAdmin.Components.Form.SharedText, :content, scope}, :error)
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end
  end

  @doc """
  The page sends what it holds, as it does when it is back or another of its
  editor's tabs takes over. `draft` is what its form named its draft when that was
  typed. Without it, it is what the page named when it was back.
  """
  def hand_typing(view, id, typed, draft \\ nil) do
    typed = if draft, do: Enum.map(typed, &Map.put_new(&1, "draft", draft)), else: typed

    view
    |> Phoenix.LiveViewTest.with_target(cid_of(view, "##{id}-el"))
    |> Phoenix.LiveViewTest.render_hook("unstored", %{
      "inputs" => typed,
      "push" => System.unique_integer([:positive, :monotonic])
    })
  end

  @doc """
  Serializes a form the way LiveView's *recovery* would push it — `form_params/2`
  plus the `_target` the client picks.

  The `_target` is not incidental. `pushFormRecovery` has no originating element
  to name, so it substitutes **the first non-hidden named input in the form**
  (`view.ts:2631`), pushes the form under the form's `phx-change` event, and the
  server turns that name into a key path (`channel.ex`'s `decode_merge_target/1`,
  `:921`). A handler that branches on `_target` therefore sees something quite
  different on recovery than it ever sees while the user types, which is easy
  to get wrong and impossible to notice without mounting the form.
  """
  def recovery_params(html, form_selector) do
    html
    |> form_params(form_selector)
    |> Map.put("_target", recovery_target(html, form_selector))
  end

  @doc """
  The `_target` key path LiveView's form recovery would send for this form.

  Mirrors `pushFormRecovery` (`deps/phoenix_live_view/assets/js/phoenix_live_view/view.ts:2602-2631`)
  as of **phoenix_live_view 1.2.16**: form-associated, named, no `phx-change` of
  its own, first non-hidden one wins.

  A mirror of somebody else's source drifts silently on a dependency bump, so
  `form_recovery_test.exs` asserts the version this was read against. If that
  assertion fails, re-read `pushFormRecovery` before bumping the number.
  """
  def recovery_target(html, form_selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(form_selector)
    |> Floki.find("input, select, textarea")
    |> Enum.map(fn {tag, attrs, children} ->
      {tag, Map.new(attrs), children}
    end)
    |> Enum.reject(fn {_, attrs, _} ->
      Map.get(attrs, "name", "") == "" or Map.has_key?(attrs, "phx-change") or
        Map.get(attrs, "type") in ["button", "submit", "reset"]
    end)
    |> then(fn candidates ->
      Enum.find(candidates, fn {_, attrs, _} -> Map.get(attrs, "type") != "hidden" end) ||
        List.first(candidates)
    end)
    |> case do
      nil -> []
      {_, attrs, _} -> attrs |> Map.fetch!("name") |> key_path()
    end
  end

  # "page[meta_title]" -> ["page", "meta_title"]; "upload" -> ["upload"].
  # Same route the server takes: decode, then walk down the nested map.
  defp key_path(name) do
    name |> Plug.Conn.Query.decode() |> gather_keys([]) |> Enum.reverse()
  end

  defp gather_keys(%{} = map, acc) do
    case Enum.at(map, 0) do
      {key, value} -> gather_keys(value, [key | acc])
      nil -> acc
    end
  end

  defp gather_keys([value | _], acc), do: gather_keys(value, acc)
  defp gather_keys(_, acc), do: acc
end
