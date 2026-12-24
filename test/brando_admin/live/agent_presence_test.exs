defmodule BrandoAdmin.AgentPresenceTest.PolicyForm do
  @moduledoc false
  # The fixture type with an ownership policy has no admin form route.
  use Phoenix.LiveView

  alias Brando.Authorization.{Boundary, Scope}
  alias Brando.AuthorizationTestResources.Page
  alias BrandoAdmin.LiveView.Form.Hooks

  def mount(_params, %{"user" => user, "id" => id}, socket) do
    Boundary.put_scope(Scope.standalone(user))
    socket = assign(socket, current_user: user, schema: Page, entry_id: id)
    {:cont, socket} = Hooks.on_mount({:hooks_block_sync, Page}, %{}, %{}, socket)
    {:ok, socket}
  end

  def render(assigns) do
    ~H"""
    <.live_component
      module={BrandoAdmin.Components.Form.Agents}
      id="page_form-agents"
      schema={@schema}
      entry_id={@entry_id}
      current_user={@current_user}
      read_generation={0}
    />
    """
  end
end

defmodule BrandoAdmin.AgentPresenceTest do
  # The presence tracker looks up both editors in this test's sandbox.
  # The unavailable-server case also takes a registered name off the node.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.MCPHelpers
  import Ecto.Query, only: [from: 2]

  alias Brando.AgentPresence
  alias Brando.Authorization.{Boundary, Groups, Migration, Scope}
  alias Brando.AuthorizationTestResources.Page, as: PolicyPage
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.{Pending, Record, SetFields}
  alias Brando.MCP
  alias Brando.Pages.Page
  alias Brando.SyncTest.Article
  alias Brando.Tenant.Topic
  alias BrandoAdmin.AgentPresenceTest.PolicyForm

  setup %{current_user: user} do
    setup_fetcher()
    tenant = MCP.tenant(nil, nil) |> switch!()
    token = connect_directly(enable_two_factor(user), tenant)["access_token"]
    other = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    page = page(user)
    second = page(user)
    topics = Enum.map([page, second], &AgentPresence.topic(Page, &1.id))
    on_exit(fn -> expire_topics(topics) end)

    %{
      tenant: tenant,
      token: token,
      page: page,
      second: second,
      other: other,
      other_conn: log_in_user(admin_conn(), other)
    }
  end

  defp page(user) do
    n = System.unique_integer([:positive])
    Factory.insert(:page, creator: user, title: "Page #{n}", uri: "page-#{n}", status: :draft)
  end

  defp open(conn, page) do
    {view, _html} = live_form(conn, "/admin/pages/update/#{page.id}")
    view
  end

  defp target(page), do: %{"content_type" => inspect(Page), "id" => page.id}
  defp row(view), do: view |> element(".page-presences") |> render() |> Floki.parse_fragment!()
  defp count(view, selector), do: view |> row() |> Floki.find(selector) |> length()
  defp links(view), do: Floki.attribute(row(view), ".pending-proposal", "href")
  defp path(id), do: "/admin/assistant/connected/#{id}"

  defp invoke(c, name, args) do
    assert %{"result" => %{"structuredContent" => data} = result} = call_tool(c.tenant, c.token, name, args)
    refute result["isError"], inspect(data)
    data
  end

  defp prepare(c, pages, opts \\ %{}) do
    ops =
      for page <- pages, do: %{"op" => "set_fields", "target" => target(page), "fields" => %{"title" => "Private title"}}

    args = Map.merge(%{"summary" => "Private summary", "operations" => ops}, opts)
    %{"proposal_id" => id, "applicable" => true} = invoke(c, "prepare_proposal", args)
    id
  end

  defp propose(page, user) do
    op = %SetFields{target: {Page, page.id}, fields: %{"title" => "Updated"}}
    {:ok, proposal} = Proposals.propose([op], user, origin: :mcp, client: "Another tool")
    proposal.id
  end

  # Deliver the real timers' messages without waiting three minutes. A call
  # to the server also waits for any cast the test just made.
  defp timers(topics) do
    for {{topic, _id} = key, {ref, _}} <- :sys.get_state(AgentPresence), topic in topics, do: {ref, key}
  end

  defp timer(page) do
    [timer] = timers([AgentPresence.topic(Page, page.id)])
    timer
  end

  defp expire({ref, key}), do: send(AgentPresence, {:timeout, ref, key})

  defp expire_topics(topics) do
    Enum.each(timers(topics), &expire/1)
    assert timers(topics) == []
  end

  test "both editors see one agent, including after a second call, until that call expires", c do
    a = open(c.conn, c.page)
    b = open(c.other_conn, c.page)
    for view <- [a, b], do: await_selector(view, ".page-presences[data-presence-count='2']")
    people = Floki.find(row(a), ".user-presence")
    invoke(c, "entry_outline", target(c.page))
    {first_ref, _} = first = timer(c.page)
    assert Process.read_timer(first_ref) in 170_000..180_000

    for view <- [a, b] do
      await_selector(view, ".agent-avatar")

      assert Floki.attribute(row(view), ".agent-avatar", "aria-label") == [
               "Test Client · via MCP for #{c.current_user.name}"
             ]

      assert has_element?(view, ".page-presences[data-presence-count='2']")
      assert count(view, "[data-follow-user]") == 1
      refute has_element?(view, ".agent-avatar[data-presence-user-id]")
      refute has_element?(view, "[data-field-presence-user]")
    end

    assert Floki.find(row(a), ".user-presence") == people
    invoke(c, "list_entry_media", target(c.page))
    {second_ref, _} = second = timer(c.page)
    refute Process.read_timer(first_ref)
    assert Process.read_timer(second_ref) in 170_000..180_000
    expire(first)
    assert timer(c.page) == second
    assert count(a, ".agent-avatar") == 1

    kill_live(b)
    late = open(c.other_conn, c.page)
    assert count(late, ".agent-avatar") == 1
    expire(second)
    for view <- [a, late], do: await(fn -> count(view, ".agent-avatar") == 0 end)
    assert has_element?(a, "[data-follow-user='#{c.other.id}']")
  end

  test "a reconnect, a different client with the same name, and another person", c do
    view = open(c.conn, c.page)
    invoke(c, "translation_work", target(c.page))
    token = connect_directly(c.current_user, c.tenant)["access_token"]
    invoke(%{c | token: token}, "entry_outline", target(c.page))
    assert [_] = timers([AgentPresence.topic(Page, c.page.id)])
    {:ok, auth} = MCP.OAuth.authenticate(token, c.tenant)
    Repo.update!(Ecto.Changeset.change(auth.grant, client_id: other_client_id()))
    invoke(%{c | token: token}, "entry_outline", target(c.page))
    token = connect_directly(enable_two_factor(c.other), c.tenant)["access_token"]
    invoke(%{c | token: token}, "entry_outline", target(c.page))
    await(fn -> count(view, ".agent-avatar") == 3 end)
    assert count(view, ".user-presence") == 1
    assert AgentPresence.list(Page, c.second.id) == []
  end

  test "failed and listing calls leave no presence, nor does a rolled-back call", c do
    target = target(c.page)

    for {name, args} <- [
          {"entry_outline", Map.put(target, "block_uid", "missing")},
          {"preview_proposal", %{"proposal_id" => Ecto.UUID.generate(), "target" => target}}
        ] do
      assert %{"result" => %{"isError" => true}} = call_tool(c.tenant, c.token, name, args)
    end

    invoke(c, "search_entries", Map.put(target, "query", c.page.title))

    assert {:error, :abort} =
             Brando.Repo.transaction(fn ->
               invoke(c, "entry_outline", target)
               Brando.Repo.rollback(:abort)
             end)

    assert timers([AgentPresence.topic(Page, c.page.id)]) == []
  end

  defmodule PrivatePresence do
    @moduledoc false
    use Phoenix.Presence, otp_app: :brando, pubsub_server: BrandoIntegration.PubSub
  end

  test "losing a tracker shard also takes down its linked agent process", c do
    start_supervised!(PrivatePresence)

    worker =
      start_supervised!(%{id: AgentPresence, start: {GenServer, :start_link, [AgentPresence, %{}]}, restart: :temporary})

    monitor = Process.monitor(worker)
    topic = AgentPresence.topic(Page, c.page.id)
    {:ok, _} = PrivatePresence.track(worker, topic, "tool", %{})
    shard = Phoenix.Tracker.Shard.name_for_number(PrivatePresence, 0)
    Process.exit(Process.whereis(shard), :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
  end

  test "a call survives a missing agent process and the next call restores the avatar", c do
    pid = Process.whereis(AgentPresence)
    Process.unregister(AgentPresence)

    try do
      assert invoke(c, "entry_outline", target(c.page))["id"] == c.page.id
    after
      Process.register(pid, AgentPresence)
    end

    assert AgentPresence.list(Page, c.page.id) == []
    invoke(c, "entry_outline", target(c.page))
    assert timer(c.page)
    assert [_] = AgentPresence.list(Page, c.page.id)
  end

  defp article(c) do
    attrs = %{title: "Tittel", slug: "source-#{c.page.id}", language: "no", status: "published"}
    {:ok, source} = Brando.SyncTest.create_article(attrs, c.current_user)
    source
  end

  defp article_target(article), do: %{"content_type" => inspect(Article), "id" => article.id}

  test "reading a translation's work also shows activity on its source", c do
    source = article(c)
    {:ok, translation} = Brando.Translations.create_target(Article, source.id, :en, c.current_user)
    topics = for entry <- [source, translation], do: AgentPresence.topic(Article, entry.id)
    on_exit(fn -> expire_topics(topics) end)

    bad = Map.put(article_target(translation), "language", "no")
    assert %{"result" => %{"isError" => true}} = call_tool(c.tenant, c.token, "translation_work", bad)
    assert timers(topics) == []
    result = invoke(c, "translation_work", article_target(translation))
    assert result["source"]["id"] == source.id
    assert length(timers(topics)) == 2
    assert [_] = AgentPresence.list(Article, source.id)
    assert [_] = AgentPresence.list(Article, translation.id)
  end

  test "preparing text for an existing translation renews activity on the source only as a read", c do
    source = article(c)
    {:ok, translation} = Brando.Translations.create_target(Article, source.id, :en, c.current_user)
    target = article_target(translation)
    work = invoke(c, "translation_work", target)
    texts = Map.new(work["units"], &{&1["key"], "Title"})
    op = %{"op" => "translate", "target" => target, "source_digest" => work["source_digest"], "texts" => texts}
    assert_translation_activity(c, source, translation, op)
  end

  test "preparing a translation sync shows source activity without a pending mark", c do
    source = article(c)
    {:ok, translation} = Brando.Translations.create_target(Article, source.id, :en, c.current_user)
    {:ok, _} = Brando.SyncTest.update_article(source.id, %{year: 2001}, c.current_user)
    {:ok, source} = Brando.Translations.load_entry(Article, source.id)
    Brando.Translations.source_saved(source)
    op = %{"op" => "sync_translation", "target" => article_target(translation)}
    assert_translation_activity(c, source, translation, op)
  end

  defp assert_translation_activity(c, source, translation, op) do
    topics = for entry <- [source, translation], do: AgentPresence.topic(Article, entry.id)
    on_exit(fn -> expire_topics(topics) end)
    expire_topics(topics)
    result = invoke(c, "prepare_proposal", %{"summary" => "Translate", "operations" => [op]})
    assert result["applicable"], inspect(result["problems"])
    assert Pending.list(Article, source.id, c.current_user) == []
    assert [_] = Pending.list(Article, translation.id, c.current_user)
    assert length(timers(topics)) == 2
    assert [_] = AgentPresence.list(Article, source.id)
  end

  defp translation_proposal(source) do
    op = %{"op" => "create_translation", "source" => article_target(source), "language" => "en", "ref" => "english"}
    %{"summary" => "Translate", "operations" => [op]}
  end

  test "a translation proposal cannot announce a source the tool may not read", c do
    source = article(c)
    topic = AgentPresence.topic(Article, source.id)
    on_exit(fn -> expire_topics([topic]) end)
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    {user, _} = group_member!(Scope.standalone(c.current_user), ~w(brando.admin.access brando.mcp.connect))
    token = connect_directly(enable_two_factor(user), c.tenant)["access_token"]
    result = invoke(%{c | token: token}, "prepare_proposal", translation_proposal(source))
    refute result["applicable"]
    assert timers([topic]) == []
  end

  test "creating a translation reads its source without proposing a change to it", c do
    source = article(c)
    topic = AgentPresence.topic(Article, source.id)
    on_exit(fn -> expire_topics([topic]) end)
    result = invoke(c, "prepare_proposal", translation_proposal(source))
    assert result["applicable"]
    assert {:ok, record} = Proposals.get(result["proposal_id"], c.current_user)
    assert record.fingerprints == %{}
    assert Pending.list(Article, source.id, c.current_user) == []
    assert [_] = timers([topic])
    assert [_] = AgentPresence.list(Article, source.id)
  end

  defp website(conn, page) do
    key = Brando.FrontendEdit.Fields.key(Page, page.id, :title)
    {view, _html} = live_form(conn, "/admin/frontend-edit?field=#{key}")
    view
  end

  test "website editors see live activity, private marks and owner links beside human presence", c do
    put_test_env(Brando.FrontendEdit, enabled: true)
    owner = website(c.conn, c.page)
    colleague = website(c.other_conn, c.page)
    await_selector(owner, "[data-testid=frontend-edit-presence]")
    id = prepare(c, [c.page])
    for view <- [owner, colleague], do: await_selector(view, ".agent-avatar")
    await_selector(owner, "a.pending-proposal[href='#{path(id)}']")
    await_selector(colleague, "span.pending-proposal")
    refute render(colleague) =~ id

    expire(timer(c.page))

    for view <- [owner, colleague] do
      await(fn -> not has_element?(view, ".agent-avatar") end)
      assert has_element?(view, ".pending-proposal")
      assert has_element?(view, "[data-testid=frontend-edit-presence]")
    end

    :ok = Proposals.cancel(id, c.current_user)
    for view <- [owner, colleague], do: await(fn -> not has_element?(view, ".pending-proposal") end)
  end

  test "a noncanonical route subscribes once to the resolved entry's activity and proposals", c do
    {view, _html} = live_form(c.conn, "/admin/pages/update/00#{c.page.id}")
    id = prepare(c, [c.page])
    await_selector(view, ".agent-avatar")
    await(fn -> links(view) == [path(id)] end)
    expire(timer(c.page))
    await(fn -> count(view, ".agent-avatar") == 0 end)
    :ok = Proposals.cancel(id, c.current_user)
    await(fn -> links(view) == [] end)

    subscriptions = Registry.keys(Brando.pubsub(), view.pid)

    for event <- ~w(agents proposals) do
      assert Enum.count(subscriptions, &(&1 == Topic.entry(event, Page, c.page.id))) == 1
      refute Topic.entry(event, Page, "00#{c.page.id}") in subscriptions
    end
  end

  test "save and continue starts activity on the newly saved page", c do
    {view, _} = live_form(c.conn, "/admin/pages/create")
    refute has_element?(view, ".entry-agents")
    params = %{"page" => %{"title" => "New page", "uri" => "new-page-#{c.page.id}"}}
    view |> form("#page_form_form", params) |> render_change()
    view |> element("#save-dropdown button", "Save and continue editing") |> render_click()
    assert_push_event(view, "b:submit", %{})
    view |> element("#page_form_form") |> render_submit()
    assert_push_event(view, "b:submit", %{})
    view |> element("#page_form_form") |> render_submit()
    "/admin/pages/update/" <> id = assert_patch(view)
    page = Repo.get!(Page, id)
    on_exit(fn -> expire_topics([AgentPresence.topic(Page, page.id)]) end)
    proposal = prepare(c, [page])
    await_selector(view, ".agent-avatar")
    await(fn -> links(view) == [path(proposal)] end)
  end

  test "another editor's save can change record read access without a grant change", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    id = c.page.id
    topic = AgentPresence.topic(PolicyPage, id)
    on_exit(fn -> expire_topics([topic]) end)
    AgentPresence.touch({PolicyPage, id}, "client", "Assistant", :mcp, c.current_user)
    assert [_] = timers([topic])
    session = %{"user" => c.current_user, "id" => id}
    {:ok, view, _} = live_isolated(c.conn, PolicyForm, session: session)
    assert has_element?(view, ".agent-avatar")

    Repo.update_all(from(p in Page, where: p.id == ^id), set: [creator_id: c.other.id])
    send(view.pid, {:entry_saved, %{tab: "another", user_id: c.other.id}})
    await_selector(view, ".entry-agents[hidden]")

    Repo.update_all(from(p in Page, where: p.id == ^id), set: [creator_id: c.current_user.id])
    send(view.pid, {:entry_saved, %{tab: "another", user_id: c.other.id}})
    await_selector(view, ".agent-avatar")
  end

  test "losing read alone clears both indicators until read is restored", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    scope = Scope.standalone(c.current_user)
    join_group!(scope, editor, ~w(brando.admin.access brando.pages.update brando.assistant.use))
    read = join_group!(scope, editor, ["brando.pages.read"])
    conn = log_in_user(admin_conn(), editor)
    id = propose(c.page, editor)
    invoke(c, "entry_outline", target(c.page))
    assert timer(c.page)
    put_test_env(Brando.FrontendEdit, enabled: true)
    view = open(conn, c.page)
    sidebar = website(conn, c.page)
    assert links(view) == [path(id)]
    for editor_view <- [view, sidebar], do: assert(has_element?(editor_view, ".agent-avatar"))

    assert {:ok, _} = Groups.remove_member(scope, read.id, editor.id)
    for editor_view <- [view, sidebar], do: await_selector(editor_view, ".entry-agents[hidden]")
    expire(timer(c.page))
    assert timers([AgentPresence.topic(Page, c.page.id)]) == []
    prepare(c, [c.page])
    assert timer(c.page)

    for editor_view <- [view, sidebar], source <- [AgentPresence, Pending] do
      send(editor_view.pid, {source, :changed})
      assert has_element?(editor_view, ".entry-agents[hidden]")
      refute has_element?(editor_view, ".agent-avatar, .pending-proposal")
    end

    # The form itself may redirect on a fresh mount without read access.
    # Check the component's first render in the same scope independently.
    Boundary.with_scope(Scope.standalone(editor), fn ->
      html =
        render_component(BrandoAdmin.Components.Form.Agents,
          id: "page_form-agents",
          schema: Page,
          entry_id: c.page.id,
          current_user: editor,
          read_generation: 0
        )

      assert Floki.find(Floki.parse_fragment!(html), ".entry-agents[hidden]") != []
    end)

    assert {:ok, _} = Groups.add_member(scope, read.id, editor.id)

    for editor_view <- [view, sidebar] do
      await_selector(editor_view, ".agent-avatar")
      assert has_element?(editor_view, "a.pending-proposal[href='#{path(id)}']")
      assert has_element?(editor_view, "span.pending-proposal")
    end
  end

  test "only the owner gets a review link, and a colleague sees no private details or share", c do
    owner = open(c.conn, c.page)
    other = open(c.other_conn, c.page)
    id = prepare(c, [c.page, c.second])
    await_selector(owner, "a.pending-proposal")
    await_selector(other, "span.pending-proposal")
    assert links(owner) == [path(id)]
    assert links(other) == []
    refute render(other) =~ id

    for view <- [owner, other] do
      html = view |> row() |> Floki.raw_html()
      for private <- ["Private summary", "Private title", c.second.title, "/shared/"], do: refute(html =~ private)
    end

    assert {:ok, review, _} = live(c.conn, path(id))
    assert has_element?(review, ".assistant-card", "Private title")
    assert {:ok, refused, _} = live(c.other_conn, path(id))
    refute has_element?(refused, ".assistant-card")
    refute render(refused) =~ "Private summary"
    assert timer(c.second)
    assert links(open(c.conn, c.second)) == [path(id)]
  end

  test "a colleague needs the owner's explicit share, and discarding clears both editors' marks", c do
    id = prepare(c, [c.page])
    owner = open(c.conn, c.page)
    colleague = open(c.other_conn, c.page)
    assert has_element?(colleague, "span.pending-proposal")
    assert {:ok, review, _} = live(c.conn, path(id))
    refute has_element?(review, "#assistant-review-link")
    html = render_click(review, "share_review", %{})
    [url] = Floki.attribute(Floki.parse_fragment!(html), "#assistant-review-link", "value")
    assert {:ok, shared, _} = live(c.other_conn, URI.parse(url).path)
    assert has_element?(shared, ".assistant-card", "Private title")
    assert links(colleague) == []
    refute render(colleague) =~ url

    review |> element("button[phx-click=cancel_proposal]") |> render_click()
    for view <- [owner, colleague], do: await(fn -> count(view, ".pending-proposal") == 0 end)
  end

  test "a link already rendered cannot open the review after access is withdrawn", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Migration.run()
    editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    scope = Scope.standalone(c.current_user)
    join_group!(scope, editor, ~w(brando.admin.access brando.pages.read brando.pages.update))
    group = join_group!(scope, editor, ["brando.assistant.use"])
    conn = log_in_user(admin_conn(), editor)
    id = propose(c.page, editor)
    view = open(conn, c.page)
    [link] = links(view)
    assert link == path(id)
    assert {:ok, _} = Groups.remove_member(scope, group.id, editor.id)
    await(fn -> links(view) == [] end)
    assert has_element?(view, "span.pending-proposal")
    assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = live(conn, link)
  end

  test "each version marks just its destinations, including a replacement on a different page", c do
    a = open(c.conn, c.page)
    b = open(c.conn, c.second)
    id = prepare(c, [c.page])
    await(fn -> links(a) == [path(id)] end)
    assert links(b) == []
    second = propose(c.page, c.current_user)
    await(fn -> links(a) == [path(second), path(id)] end)
    replacement = prepare(c, [c.second], %{"replaces" => id})
    await(fn -> links(a) == [path(second)] and links(b) == [path(replacement)] end)
    :ok = Proposals.cancel(second, c.current_user)
    await(fn -> count(a, ".pending-proposal") == 0 end)
    expire(timer(c.second))
    await(fn -> count(b, ".agent-avatar") == 0 end)
    assert links(b) == [path(replacement)]
    invoke(c, "cancel_proposal", %{"proposal_id" => replacement})
    await(fn -> count(b, ".pending-proposal") == 0 and count(b, ".agent-avatar") == 1 end)
  end

  test "preview touches just its page, approval keeps the mark and application removes it", c do
    view = open(c.conn, c.page)
    id = prepare(c, [c.page, c.second])
    await(fn -> links(view) == [path(id)] end)
    expire(timer(c.page))
    expire(timer(c.second))
    invoke(c, "preview_proposal", %{"proposal_id" => id, "target" => target(c.page), "preview_target" => "blocks"})
    assert timer(c.page)
    assert AgentPresence.list(Page, c.second.id) == []
    assert {:ok, _} = Proposals.approve(id, 1, c.current_user)
    colleague = open(c.other_conn, c.page)
    assert has_element?(colleague, "span.pending-proposal")
    assert links(colleague) == []
    assert links(view) == [path(id)]
    assert {:ok, _} = Proposals.apply(id, 1, c.current_user)
    await(fn -> count(view, ".pending-proposal") == 0 end)
  end

  test "the first deadline removes just the expired mark with no further calls", c do
    view = open(c.conn, c.page)
    id = propose(c.page, c.current_user)
    await(fn -> links(view) == [path(id)] end)

    {:ok, second} =
      Brando.Repo.transaction(fn ->
        second = propose(c.page, c.current_user)

        Repo.update_all(from(r in Record, where: r.id == ^second),
          set: [expires_at: DateTime.add(DateTime.utc_now(), 750, :millisecond)]
        )

        second
      end)

    await(fn -> links(view) == [path(second), path(id)] end)
    await(fn -> links(view) == [path(id)] end)
  end

  test "a copy to another page holds both baselines but only marks the destination", c do
    %{identity: source, naming: destination} = Brando.ProposalFixtures.context()
    uid = hd(Repo.preload(source, entry_blocks: :block).entry_blocks).block.uid
    copy = %Proposals.CopyBlock{target: {Page, source.id}, block_uid: uid, to_target: {Page, destination.id}}
    {:ok, proposal} = Proposals.propose([copy], c.current_user, origin: :mcp)
    assert map_size(proposal.fingerprints) == 2
    assert Pending.list(Page, source.id, c.current_user) == []
    assert [%{id: id}] = Pending.list(Page, destination.id, c.current_user)
    assert id == proposal.id
  end

  test "a rollback announces neither the cancelled proposal nor its replacement", c do
    id = propose(c.page, c.current_user)
    view = open(c.conn, c.page)
    Phoenix.PubSub.subscribe(Brando.pubsub(), Topic.entry("proposals", Page, c.page.id))

    assert {:error, :abort} =
             Brando.Repo.transaction(fn ->
               :ok = Proposals.cancel(id, c.current_user)
               propose(c.page, c.current_user)
               Brando.Repo.rollback(:abort)
             end)

    refute_received {Pending, :changed}
    assert links(view) == [path(id)]
    assert [%{id: ^id}] = Pending.list(Page, c.page.id, c.current_user)
  end
end
