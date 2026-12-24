defmodule BrandoAdmin.AgentPresenceTest do
  # The presence tracker looks up both editors in this test's sandbox.
  # The unavailable-server case also takes a registered name off the node.
  use Brando.LiveCase, async: false

  import Brando.EditSessionEditors, only: [await: 1]
  import Brando.MCPHelpers
  import Ecto.Query, only: [from: 2]

  alias Brando.AgentPresence
  alias Brando.Authorization.{Groups, Migration, Scope}
  alias Brando.Content.Proposals
  alias Brando.Content.Proposals.{Pending, Record, SetFields}
  alias Brando.MCP
  alias Brando.Pages.Page
  alias Brando.Tenant.Topic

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

  test "an unavailable tracker cannot fail the call", c do
    pid = Process.whereis(AgentPresence)
    Process.unregister(AgentPresence)

    try do
      assert invoke(c, "entry_outline", target(c.page))["id"] == c.page.id
    after
      Process.register(pid, AgentPresence)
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
