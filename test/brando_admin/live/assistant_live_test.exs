defmodule BrandoAdmin.AssistantLiveTest do
  # Not async: it configures Brando.AI and :release_static_path in the
  # application environment, which every test reads
  use Brando.LiveCase, async: false
  use Brando.Test
  import Ecto.Query, only: [from: 2]
  alias Brando.AI.Agent
  alias Brando.AIStub
  alias Brando.Content.Transfer.Catalog
  alias Brando.Pages.Page

  # The conversation is what these cassettes test; the system prompt and the
  # tools' descriptions change with the product and are tested on their own.
  @cassette_opts [match_on: [:model, :messages, :tool_names, :params]]

  setup %{current_user: user} do
    AIStub.configure()
    fixtures = Brando.ProposalFixtures.context()
    Brando.Content.create_identifier(Page, fixtures.identity)
    Map.merge(fixtures, %{current_user: user})
  end

  # Ids the recorded tool calls name, written as "{{name}}" in the cassettes.
  defp bind(c) do
    Brando.AI.Cassette.bind(
      identity: c.identity.id,
      identity_entry: "Brando.Pages.Page:#{c.identity.id}",
      identity_uri: c.identity.uri,
      text_module: "local:#{c.text_module.id}"
    )
  end

  defp eventually(view, fun, tries \\ 200) do
    html = render(view)

    cond do
      fun.(html) -> html
      tries == 0 -> flunk("Timed out waiting for the view. Last render:\n" <> html)
      true -> Process.sleep(50) && eventually(view, fun, tries - 1)
    end
  end

  defp review_state(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    proposal = assigns.proposal && Map.take(assigns.proposal, [:id, :version, :status, :problems])

    # Read after the failed render: whether a render now shows the proposal
    # tells a late event from a wrong render
    "The view holds: " <>
      inspect(
        rendered?: render(view) =~ "Ready for your review",
        review: length(assigns.review),
        proposal: proposal,
        error: assigns.error,
        conversation_proposal: assigns.conversation && assigns.conversation.proposal_id,
        run: assigns.run && assigns.run.status,
        receipt?: not is_nil(assigns.receipt),
        preview?: not is_nil(assigns.preview)
      )
  end

  test "an empty workspace explains the next step", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/admin/assistant")
    assert html =~ "No proposal yet"
    assert html =~ "Describe the changes you want"
  end

  describe "opened from the block editor" do
    @tag cassette: "assistant/selected_entry", cassette_opts: @cassette_opts
    test "shows the selected entry and starts the conversation on it", %{conn: conn} = c do
      bind(c)
      path = "/admin/assistant?content_type=Brando.Pages.Page&id=#{c.identity.id}&field=blocks"
      {:ok, view, html} = live(conn, path)

      assert html =~ "Working on"
      assert has_element?(view, "#assistant-destination a[href='/admin/pages/update/#{c.identity.id}']", "Identity")
      assert has_element?(view, "#assistant-destination dd", "Blocks")
      assert html =~ "The assistant reads the saved entry. Unsaved changes in the editor are not included"
      # Opening the workspace writes nothing, not even a conversation.
      assert Agent.list_conversations(c.current_user) == []

      view |> form("#assistant-composer", %{message: "Tighten the introduction"}) |> render_submit()
      [conversation] = Agent.list_conversations(c.current_user)
      assert_patch(view, "/admin/assistant/#{conversation.id}")
      assert %{"content_type" => "Brando.Pages.Page", "field" => "blocks", "title" => "Identity"} = conversation.target

      eventually(view, &(&1 =~ "Which part of Identity should change?"))
      assert has_element?(view, "#assistant-destination", "Identity")
      assert length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks) == 3

      # A new conversation starts without the entry.
      view |> element("a", "New conversation") |> render_click()
      refute has_element?(view, "#assistant-destination")
    end

    test "an entry that cannot be used is not selected", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant?content_type=Brando.Pages.Page&id=-1&field=blocks")
      refute has_element?(view, "#assistant-destination")

      {:ok, view, _} = live(conn, "/admin/assistant?content_type=Brando.Pages.Page&id=#{c.identity.id}&field=nope")
      refute has_element?(view, "#assistant-destination")
    end
  end

  describe "Build with AI in the block editor" do
    # An empty field offers it in its card; a field with blocks by its label.
    # Only one is ever rendered.
    setup do
      %{empty: Factory.insert(:page, title: "Empty page", uri: "empty-page", language: :en)}
    end

    test "an empty field links to the assistant from its card", %{conn: conn} = c do
      {view, _html} = live_form(conn, "/admin/pages/update/#{c.empty.id}")
      html = await_selector(view, "[data-testid=build-with-ai]")
      [href] = html |> Floki.parse_document!() |> Floki.attribute("[data-testid=build-with-ai]", "href")

      assert %URI{path: "/admin/assistant", query: query} = URI.parse(href)

      assert URI.decode_query(query) == %{
               "content_type" => "Brando.Pages.Page",
               "id" => to_string(c.empty.id),
               "field" => "blocks"
             }

      # A new tab: the editor, and anything unsaved in it, stays open.
      assert has_element?(view, ".blocks-welcome a[data-testid=build-with-ai][target=_blank]", "Build with AI")
      refute has_element?(view, ".block-field-assistant")
    end

    test "a field with blocks links to the assistant from its label", %{conn: conn} = c do
      {view, _html} = live_form(conn, "/admin/pages/update/#{c.identity.id}")
      html = await_selector(view, ".block-field-assistant [data-testid=build-with-ai]")
      [href] = html |> Floki.parse_document!() |> Floki.attribute("[data-testid=build-with-ai]", "href")

      assert %URI{path: "/admin/assistant", query: query} = URI.parse(href)

      assert URI.decode_query(query) == %{
               "content_type" => "Brando.Pages.Page",
               "id" => to_string(c.identity.id),
               "field" => "blocks"
             }

      assert has_element?(view, ".block-field-assistant a.ai-action.is-compact[target=_blank]", "Build with AI")
      refute has_element?(view, ".blocks-welcome")
    end

    test "asks to save a new entry first", %{conn: conn} do
      {view, _html} = live_form(conn, "/admin/pages/create")
      await_selector(view, ".blocks-welcome")
      assert has_element?(view, ".blocks-welcome button[disabled][data-testid=build-with-ai]", "Build with AI")
      assert has_element?(view, ".blocks-welcome-hint", "Save the entry to build it with AI")
      refute has_element?(view, "a[data-testid=build-with-ai]")
      refute has_element?(view, ".block-field-assistant")
    end

    test "is hidden without a model", %{conn: conn} = c do
      Application.delete_env(:brando, Brando.AI)
      {view, _html} = live_form(conn, "/admin/pages/update/#{c.empty.id}")
      await_selector(view, ".blocks-welcome")
      refute has_element?(view, "[data-testid=build-with-ai]")

      {view, _html} = live_form(conn, "/admin/pages/update/#{c.identity.id}")
      await_selector(view, "[data-block-uid]")
      refute has_element?(view, "[data-testid=build-with-ai]")
    end

    test "is hidden for users without the assistant permission", c do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      alias Brando.Authorization.{Catalog, Groups, Scope}
      editor = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      scope = Scope.standalone(c.current_user)

      {:ok, group} =
        Groups.create(scope, %{name: "Page editors"}, [
          Catalog.get(:access, :backend).key,
          Catalog.get(:read, Page).key,
          Catalog.get(:update, Page).key
        ])

      {:ok, :ok} = Groups.add_member(scope, group.id, editor.id)
      conn = log_in_user(build_conn(), editor)

      {view, _html} = live_form(conn, "/admin/pages/update/#{c.empty.id}")
      await_selector(view, ".blocks-welcome")
      refute has_element?(view, "[data-testid=build-with-ai]")
      # Nor are they told where templates are added: they cannot add one.
      refute has_element?(view, ".blocks-welcome-note")

      {:ok, assistants} = Groups.create(scope, %{name: "Assistant users"}, [Catalog.get(:use, :assistant).key])
      {:ok, :ok} = Groups.add_member(scope, assistants.id, editor.id)
      {view, _html} = live_form(conn, "/admin/pages/update/#{c.empty.id}")
      await_selector(view, ".blocks-welcome [data-testid=build-with-ai]")
      {view, _html} = live_form(conn, "/admin/pages/update/#{c.identity.id}")
      await_selector(view, ".block-field-assistant [data-testid=build-with-ai]")
    end
  end

  @tag cassette: "assistant/text_block_proposal", cassette_opts: @cassette_opts
  test "a message produces a reviewed proposal that one click applies", %{conn: conn} = c do
    bind(c)
    {:ok, view, _} = live(conn, "/admin/assistant")
    view |> form("#assistant-composer", %{message: "Add a text block to Identity"}) |> render_submit()
    [conversation] = Agent.list_conversations(c.current_user)
    assert_patch(view, "/admin/assistant/#{conversation.id}")

    # The proposal arrives before the model's final reply.
    html = eventually(view, &(&1 =~ "Prepared a text block for Identity."))
    # The reply once showed before the proposal (the two tests below). CI
    # cuts the page short, so say what the view holds.
    assert html =~ "Ready for your review", review_state(view)
    # A step's search words, content type and version are marked out; the
    # quotes stay with the words, so the font's kerning holds.
    assert has_element?(view, ".assistant-steps li", "Searched for “Ident” in Pages")
    assert has_element?(view, ".assistant-step-term", "“Ident”")
    assert has_element?(view, ".assistant-step-type", "Pages")
    assert has_element?(view, ".assistant-steps li", "Prepared version 1 of the proposal")
    assert has_element?(view, ".assistant-steps strong", "1")
    assert html =~ "Add a Text block"
    assert html =~ "Written in the assistant"
    assert html =~ "Live page"
    assert length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks) == 3

    view |> element("button.assistant-apply") |> render_click()
    html = eventually(view, &(&1 =~ "Applied"))
    assert html =~ "The changes are saved"
    assert length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks) == 4
    refute has_element?(view, "button.assistant-apply")
  end

  # The page reads every message on each message event, so a run that finished
  # meanwhile shows its reply while the run's proposal event is still queued.
  test "a reply read ahead of its proposal event shows with the proposal", %{conn: conn, current_user: user} = c do
    {:ok, conversation} = Agent.start_conversation(user)
    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")

    {:ok, proposal} =
      [%Brando.Content.Proposals.InsertBlock{target: {Page, c.identity.id}, module: c.case_module.id}]
      |> Brando.Content.Proposals.propose(user, conversation_id: conversation.id)

    conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()
    message = &Brando.Repo.insert!(struct(Agent.Message, Map.put(&1, :conversation_id, conversation.id)))
    asked = message.(%{role: "user", content: "Add a text block to Identity"})
    arguments = Jason.encode!(%{})

    message.(%{
      role: "assistant",
      tool_calls: [%{"id" => "call-1", "name" => "prepare_proposal", "arguments" => arguments}]
    })

    result = Jason.encode!(%{proposal_id: proposal.id, version: 1, problems: []})
    message.(%{role: "tool", tool_call_id: "call-1", tool_name: "prepare_proposal", content: result})
    message.(%{role: "assistant", content: "Prepared a text block for Identity."})

    # Only the editor's own message has reached the page.
    send(view.pid, {:agent, conversation.id, {:message, asked}})
    html = render(view)
    assert html =~ "Prepared a text block for Identity."
    assert html =~ "Ready for your review"
  end

  test "a reply written while the page opens shows with its proposal", %{conn: conn, current_user: user} = c do
    {:ok, conversation} = Agent.start_conversation(user)

    {:ok, proposal} =
      [%Brando.Content.Proposals.InsertBlock{target: {Page, c.identity.id}, module: c.case_module.id}]
      |> Brando.Content.Proposals.propose(user, conversation_id: conversation.id)

    # The run finishes between the page's read of the conversation and its
    # read of the messages.
    finish = fn ->
      conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()
      result = Jason.encode!(%{proposal_id: proposal.id, version: 1, problems: []})

      for message <- [
            %{role: "tool", tool_call_id: "call-1", tool_name: "prepare_proposal", content: result},
            %{role: "assistant", content: "Prepared a text block for Identity."}
          ],
          do: Brando.Repo.insert!(struct(Agent.Message, Map.put(message, :conversation_id, conversation.id)))
    end

    id = make_ref()
    test = self()
    # The query's params hold the id dumped to its 16 bytes.
    uuid = Ecto.UUID.dump!(conversation.id)

    :telemetry.attach(
      id,
      BrandoIntegration.Repo.config()[:telemetry_prefix] ++ [:query],
      fn _event, _measurements, metadata, _config ->
        if self() != test and metadata.source == "ai_conversations" and uuid in metadata.params do
          :telemetry.detach(id)
          finish.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, _view, html} = live(conn, "/admin/assistant/#{conversation.id}")
    assert html =~ "Prepared a text block for Identity."
    assert html =~ "Ready for your review"
  end

  # Audit F49: the step labels split on a character a stored title could hold
  describe "a conversation that read an unusual value" do
    defp conversation_with_step(c, name, arguments, result) do
      {:ok, conversation} = Agent.start_conversation(c.current_user)

      Brando.Repo.insert!(%Agent.Message{
        conversation_id: conversation.id,
        role: "assistant",
        tool_calls: [%{"id" => "call-1", "name" => name, "arguments" => Jason.encode!(arguments)}]
      })

      Brando.Repo.insert!(%Agent.Message{
        conversation_id: conversation.id,
        role: "tool",
        tool_call_id: "call-1",
        tool_name: name,
        content: Jason.encode!(result)
      })

      conversation
    end

    test "opens, and shows a title holding the step marker", %{conn: conn} = c do
      mark = "\u{E000}"

      for {title, shown} <- [
            {"Tit#{mark}le", "Title"},
            {"#{mark}a#{mark}b#{mark}", "ab"},
            {"#{mark}unknown:kind#{mark}", "unknown:kind"},
            {"#{mark}strong:x#{mark}", "strong:x"}
          ] do
        conversation = conversation_with_step(c, "entry_outline", %{}, %{"title" => title})
        {:ok, view, html} = live(conn, "/admin/assistant/#{conversation.id}")

        assert has_element?(view, ".assistant-step-term", shown)
        refute html =~ mark
      end
    end

    test "opens when a model's arguments are not text", %{conn: conn} = c do
      for {name, arguments, result} <- [
            {"search_entries", %{"query" => %{"a" => 1}}, %{}},
            {"search_entries", %{"query" => ["a"], "content_type" => %{"a" => 1}}, %{}},
            {"search_assets", %{"query" => %{"a" => 1}}, %{}},
            {"describe_content_type", %{"content_type" => ["a"]}, %{}},
            {"attach_folder", %{}, %{"folder" => %{"path" => %{"a" => 1}}, "attached" => []}},
            {"prepare_proposal", %{}, %{"version" => %{"a" => 1}}},
            {"request_media", %{"reason" => %{"a" => 1}, "count" => "two"}, %{"suggested" => "not a list"}},
            {"request_media", %{"reason" => ["a"], "count" => %{"a" => 1}}, %{"suggested" => %{"a" => 1}}},
            {"request_media", %{"kind" => ["a"]}, %{"suggested" => ["1", nil, %{"a" => 1}, 1.5, [1], -1, 2 ** 70]}}
          ] do
        conversation = conversation_with_step(c, name, arguments, result)
        assert {:ok, _view, _html} = live(conn, "/admin/assistant/#{conversation.id}")
      end
    end

    test "a media request shows what it can of what is stored", %{conn: conn} = c do
      image = Brando.Factory.insert(:image, creator: c.current_user)

      conversation =
        conversation_with_step(c, "request_media", %{"reason" => "Photos", "count" => 2}, %{
          "suggested" => [image.id, "1", %{"a" => 1}]
        })

      {:ok, view, _html} = live(conn, "/admin/assistant/#{conversation.id}")
      assert has_element?(view, ".assistant-request-reason", "Photos")
      assert has_element?(view, ~s(.assistant-request-item[phx-value-id="#{image.id}"]))
      assert length(Floki.find(render(view) |> Floki.parse_document!(), ".assistant-request-item")) == 1

      conversation = conversation_with_step(c, "request_media", %{"reason" => %{"a" => 1}}, %{})
      {:ok, view, _html} = live(conn, "/admin/assistant/#{conversation.id}")
      refute has_element?(view, ".assistant-request-reason")
    end
  end

  @tag cassette: "assistant/read_entry", cassette_opts: @cassette_opts
  test "steps name what they read, and the cost so far is shown unless switched off", %{conn: conn} = c do
    bind(c)
    {:ok, view, _} = live(conn, "/admin/assistant")
    view |> form("#assistant-composer", %{message: "What is on Identity?"}) |> render_submit()
    eventually(view, &(&1 =~ "Identity has three text blocks."))
    assert has_element?(view, ".assistant-steps li", "Read “Identity”")
    assert has_element?(view, ".assistant-step-term", "“Identity”")

    [conversation] = Agent.list_conversations(c.current_user)
    run = Agent.latest_run(conversation.id, c.current_user)
    run |> Ecto.Changeset.change(cost: 0.4242) |> Brando.Repo.update!()

    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
    assert has_element?(view, ".assistant-cost", "Estimated cost so far: $0.42")

    previous = Application.get_env(:brando, Agent, [])
    Application.put_env(:brando, Agent, Keyword.put(previous, :show_cost, false))
    on_exit(fn -> Application.put_env(:brando, Agent, previous) end)

    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
    refute has_element?(view, ".assistant-cost")
  end

  # The suggested images are listed by id; the test picks its own.
  @tag cassette: "assistant/request_media", cassette_opts: @cassette_opts ++ [ignore_keys: ["suggested"]]
  test "the assistant asks for media, and the editor picks from its suggestions", %{conn: conn} = c do
    bind(c)
    {:ok, view, _} = live(conn, "/admin/assistant")
    view |> form("#assistant-composer", %{message: "Write an insight article about the typeface"}) |> render_submit()
    eventually(view, &(&1 =~ "Which images of the typeface should I use?"))

    assert has_element?(view, ".assistant-request.is-open", "The assistant asks for images")
    assert has_element?(view, ".assistant-request-reason", "Photos of the typeface")
    suggestion = ~s(.assistant-request-item[phx-value-id="#{c.image.id}"])
    assert has_element?(view, suggestion)

    view |> element(suggestion) |> render_click()
    assert has_element?(view, suggestion <> ".is-picked", "image1")

    view |> element(".assistant-request .assistant-request-use") |> render_click()
    eventually(view, &(&1 =~ "I will use image1."))
    assert has_element?(view, ".assistant-bubble", "I have attached the media. Use it.")
    refute has_element?(view, ".assistant-request.is-open")
  end

  test "uploads reserve aliases in the order they were chosen", %{conn: conn} = c do
    {:ok, conversation} = Agent.start_conversation(c.current_user)
    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")

    send(
      view.pid,
      {:assets_reserved, %{"kind" => "ai_conversation"},
       [
         %{ref: "first", asset_type: "image", filename: "big.jpg"},
         %{ref: "second", asset_type: "image", filename: "small.jpg"}
       ]}
    )

    html = eventually(view, &(&1 =~ "image2"))
    assert html =~ "Uploading…"

    # The second, smaller file finishes first and still becomes image2.
    small = Brando.Factory.insert(:image, creator_id: c.current_user.id, path: "images/small.jpg")
    send(view.pid, {:asset_ready, %{"kind" => "ai_conversation", "upload_ref" => "second"}, small})
    eventually(view, &(length(String.split(&1, "Uploading…")) == 2))

    {:ok, conversation} = Agent.get_conversation(conversation.id, c.current_user)
    assert [%{"alias" => "image1", "id" => nil}, %{"alias" => "image2", "id" => id}] = conversation.attachments
    assert id == small.id
  end

  test "the image picker browses the whole library, and picking toggles an attachment", %{conn: conn} = c do
    {:ok, conversation} = Agent.start_conversation(c.current_user)
    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")

    image =
      Brando.Factory.insert(:image,
        creator_id: c.current_user.id,
        path: "images/ferry.jpg",
        config_target: "image:Other:cover",
        status: :processed
      )

    view |> element("button[data-tooltip='Attach images from the media library']") |> render_click()
    assert has_element?(view, "#image-picker [data-id='#{image.id}']")

    render_click(view, "select_image", %{"id" => to_string(image.id)})
    {:ok, conversation} = Agent.get_conversation(conversation.id, c.current_user)
    assert [%{"alias" => "image1", "kind" => "image", "id" => id}] = conversation.attachments
    assert id == image.id

    render_click(view, "select_image", %{"id" => to_string(image.id)})
    {:ok, conversation} = Agent.get_conversation(conversation.id, c.current_user)
    assert conversation.attachments == []
  end

  test "the video picker attaches a video, and the attachment's Remove takes it off", %{conn: conn} = c do
    {:ok, conversation} = Agent.start_conversation(c.current_user)
    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
    video = Brando.Factory.insert(:video, title: "Studio tour", creator_id: c.current_user.id)

    view |> element("button[data-tooltip='Attach videos from the media library']") |> render_click()
    view |> element("#video-picker [data-id='#{video.id}']") |> render_click()
    {:ok, conversation} = Agent.get_conversation(conversation.id, c.current_user)
    assert [%{"alias" => "video1", "kind" => "video", "id" => id}] = conversation.attachments
    assert id == video.id

    view |> element(".assistant-attachment button[aria-label='Remove video1']") |> render_click()
    refute has_element?(view, ".assistant-attachment")
    {:ok, conversation} = Agent.get_conversation(conversation.id, c.current_user)
    assert conversation.attachments == []
  end

  describe "stopping and reconnecting" do
    defp sending?(view), do: has_element?(view, "button.assistant-send:not([disabled])")

    # A run on a node this page cannot hear from: its row says it works.
    defp remote_run(conversation, attrs) do
      Brando.Repo.insert!(
        struct(
          %Brando.AI.Agent.Run{conversation_id: conversation.id, scope: Brando.Content.Transfer.scope()},
          Map.merge(%{status: "running", updated_at: DateTime.utc_now()}, attrs)
        )
      )
    end

    defp age(run, seconds) do
      run
      |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), -seconds))
      |> Brando.Repo.update!()
    end

    test "a stopped run holds the conversation in every tab until its call returns", %{conn: conn} = c do
      test = self()

      # The model's first answer waits for the test (within the cassette's
      # five seconds), then asks for a tool.
      Brando.AI.Cassette.stub(fn _request ->
        send(test, {:in_call, self()})

        receive do
          :answer -> AIStub.turn({:tools, [{"list_content_types", %{}}]}, 0)
        end
      end)

      {:ok, view, _} = live(conn, "/admin/assistant")
      view |> form("#assistant-composer", %{message: "What can I edit?"}) |> render_submit()
      assert_receive {:in_call, call}, 5_000
      eventually(view, &(&1 =~ "assistant-progress"))
      refute sending?(view)
      [conversation] = Agent.list_conversations(c.current_user)

      view |> element(".assistant-progress button", "Stop") |> render_click()
      assert has_element?(view, ".assistant-progress", "Stopping…")
      refute has_element?(view, ".assistant-progress button")
      refute sending?(view)

      # A reload or a second tab sees the same, and cannot start another run.
      {:ok, other, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert has_element?(other, ".assistant-progress", "Stopping…")
      refute sending?(other)
      assert {:error, message} = Agent.send_message(conversation.id, "Hello again", c.current_user)
      assert message =~ "still working"

      send(call, :answer)
      eventually(view, fn _ -> sending?(view) end)
      eventually(other, fn _ -> sending?(other) end)
      refute has_element?(other, ".assistant-progress")

      assert %{status: "cancelled"} = Agent.latest_run(conversation.id, c.current_user)

      # The call's tool request got its cancelled result, right after it.
      assert ~w(user assistant tool) == Enum.map(Agent.messages(conversation.id, c.current_user), & &1.role)
    end

    test "a reconnected editor follows the run, and its reply arrives", %{conn: conn} = c do
      test = self()

      Brando.AI.Cassette.stub(fn _request ->
        send(test, {:in_call, self()})
        receive do: (:answer -> AIStub.turn({:text, "You can edit pages."}, 0))
      end)

      {:ok, view, _} = live(conn, "/admin/assistant")
      view |> form("#assistant-composer", %{message: "What can I edit?"}) |> render_submit()
      assert_receive {:in_call, call}, 5_000
      [conversation] = Agent.list_conversations(c.current_user)

      # The socket drops and the editor's browser mounts the conversation
      # again, while the model is still answering.
      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert has_element?(view, ".assistant-progress", "Thinking")
      assert has_element?(view, ".assistant-bubble", "What can I edit?")
      refute sending?(view)

      send(call, :answer)
      eventually(view, &(&1 =~ "You can edit pages."))
      eventually(view, fn _ -> sending?(view) end)
      refute has_element?(view, ".assistant-progress")
    end

    test "a run left behind by a restart lets the conversation go once its heartbeat stops", %{conn: conn} = c do
      {:ok, conversation} = Agent.start_conversation(c.current_user)
      run = conversation |> remote_run(%{}) |> age(61)

      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert sending?(view)
      refute has_element?(view, ".assistant-progress")
      assert Brando.Repo.get!(Brando.AI.Agent.Run, run.id).status == "interrupted"

      AIStub.script([{:text, "Back again."}])
      view |> form("#assistant-composer", %{message: "Try again"}) |> render_submit()
      eventually(view, &(&1 =~ "Back again."))
    end

    test "a run on a node the page cannot hear from is stopped, and the page follows its row", %{conn: conn} = c do
      {:ok, conversation} = Agent.start_conversation(c.current_user)
      run = remote_run(conversation, %{})

      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert has_element?(view, ".assistant-progress", "Thinking")
      view |> element(".assistant-progress button", "Stop") |> render_click()

      # Its heartbeat is fresh, so it may still write: it is stopping.
      assert Brando.Repo.get!(Brando.AI.Agent.Run, run.id).status == "stopping"
      assert has_element?(view, ".assistant-progress", "Stopping…")
      refute sending?(view)

      # Its node finishes it and writes its last message; no event reaches the page.
      Brando.Repo.insert!(%Brando.AI.Agent.Message{
        conversation_id: conversation.id,
        run_id: run.id,
        role: "assistant",
        content: "Stopped where I was."
      })

      Brando.Repo.get!(Brando.AI.Agent.Run, run.id)
      |> Ecto.Changeset.change(status: "cancelled", finished_at: DateTime.utc_now())
      |> Brando.Repo.update!()

      send(view.pid, :check_run)
      assert render(view) =~ "Stopped where I was."
      assert sending?(view)
      refute has_element?(view, ".assistant-progress")
    end

    test "a stopping run whose node went away lets the conversation go within a minute", %{conn: conn} = c do
      {:ok, conversation} = Agent.start_conversation(c.current_user)
      run = remote_run(conversation, %{status: "stopping"})

      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert has_element?(view, ".assistant-progress", "Stopping…")
      refute sending?(view)

      age(run, 61)
      send(view.pid, :check_run)
      eventually(view, fn _ -> sending?(view) end)
      assert Brando.Repo.get!(Brando.AI.Agent.Run, run.id).status == "cancelled"
    end

    test "a late event for a run does not take the page back from where the run is", %{conn: conn} = c do
      {:ok, conversation} = Agent.start_conversation(c.current_user)
      run = remote_run(conversation, %{status: "cancelled"})
      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      assert sending?(view)

      # Cancel's "stopping" arrives after the run's own "cancelled".
      send(view.pid, {:agent, conversation.id, {:run, %{run | status: "stopping"}}})
      assert sending?(view)
      refute has_element?(view, ".assistant-progress")
    end

    test "a queued event from the conversation left behind does not touch the one on screen", %{conn: conn} = c do
      {:ok, left} = Agent.start_conversation(c.current_user)
      {:ok, shown} = Agent.start_conversation(c.current_user)
      {:ok, view, _} = live(conn, "/admin/assistant/#{shown.id}")

      send(view.pid, {:agent, left.id, {:run, %Brando.AI.Agent.Run{status: "running", conversation_id: left.id}}})
      send(view.pid, {:agent, left.id, {:progress, "Reading an entry"}})
      assert sending?(view)
      refute has_element?(view, ".assistant-progress")
    end
  end

  describe "applying again" do
    setup %{current_user: user} = c do
      ops = [
        %Brando.Content.Proposals.InsertBlock{target: {Page, c.identity.id}, module: c.case_module.id},
        %Brando.Content.Proposals.SetFields{target: {Page, c.naming.id}, fields: %{uri: "naming-renamed"}}
      ]

      {:ok, conversation} = Agent.start_conversation(user)
      {:ok, proposal} = Brando.Content.Proposals.propose(ops, user, conversation_id: conversation.id)
      assert proposal.problems == []
      conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()
      Map.merge(c, %{conversation: conversation, proposal: proposal})
    end

    defp identity_blocks(c), do: length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks)

    test "an apply that rolled back can be tried again once its cause is gone", %{conn: conn} = c do
      # Another page takes the URI between review and apply.
      taken = Brando.Factory.insert(:page, uri: "naming-renamed", language: :en, creator: c.current_user)
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      html = view |> element("button.assistant-apply") |> render_click()
      assert html =~ "already in use"
      assert identity_blocks(c) == 3
      assert Brando.Repo.get!(Page, c.naming.id).uri == c.naming.uri

      Brando.Repo.delete!(taken)
      view |> element("button.assistant-apply") |> render_click()
      eventually(view, &(&1 =~ "The changes are saved"))
      refute render(view) =~ "no longer under review"
      assert identity_blocks(c) == 4
      assert Brando.Repo.get!(Page, c.naming.id).uri == "naming-renamed"
    end

    test "a second tab's click after the first applied shows the receipt and writes nothing more", %{conn: conn} = c do
      {:ok, first, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      {:ok, second, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      first |> element("button.assistant-apply") |> render_click()
      eventually(first, &(&1 =~ "The changes are saved"))
      assert identity_blocks(c) == 4

      second |> element("button.assistant-apply") |> render_click()
      eventually(second, &(&1 =~ "The changes are saved"))
      refute render(second) =~ "no longer under review"
      assert identity_blocks(c) == 4
      assert [_] = Brando.Repo.all(Brando.Content.Proposals.Receipt)
    end
  end

  test "another user's conversation is not shown", %{conn: conn} do
    other = Brando.Factory.insert(:random_user)
    {:ok, conversation} = Agent.start_conversation(other)
    assert {:error, {:live_redirect, %{to: "/admin/assistant"}}} = live(conn, "/admin/assistant/#{conversation.id}")
  end

  describe "page preview" do
    setup %{current_user: user} = c do
      uid = Brando.Utils.generate_uid()

      ops = [
        %Brando.Content.Proposals.CreateEntry{
          schema: Page,
          ref: "example_hotel",
          fields: %{title: "Example Hotel", uri: "example-hotel", language: "en", template: "default.html"}
        },
        %Brando.Content.Proposals.InsertBlock{
          target: {Page, c.identity.id},
          module: c.text_module.id,
          uid: uid,
          texts: %{body: "<p>Written in the assistant</p>"}
        }
      ]

      {:ok, conversation} = Agent.start_conversation(user)
      {:ok, proposal} = Brando.Content.Proposals.propose(ops, user, conversation_id: conversation.id)

      conversation
      |> Ecto.Changeset.change(proposal_id: proposal.id)
      |> Brando.Repo.update!()

      %{conversation: conversation, uid: uid, proposal: proposal}
    end

    defp frame_key(html) do
      [key] = Regex.run(~r/__livepreview\?key=([A-Za-z0-9_-]+)/, html, capture: :all_but_first)
      key
    end

    @tag :capture_log
    test "renders the proposed page and its saved version without saving", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      identity = "Brando.Pages.Page:#{c.identity.id}"

      view |> element(~s(button.assistant-card-preview[phx-value-key="#{identity}"])) |> render_click()
      html = render(view)
      assert html =~ "Page preview"

      # The test app's default Page view cannot render these pages: the error
      # is shown honestly, with a retry, and the named views stay available.
      assert html =~ "The page could not be rendered"
      assert has_element?(view, ~s(button[phx-click="preview"][phx-value-key="#{identity}"]), "Try again")

      html = view |> element(~s(button[phx-value-target="blocks"])) |> render_click()
      proposed_key = frame_key(html)
      assert {:ok, proposed} = Brando.LivePreview.get_cache(proposed_key)
      assert proposed =~ "Written in the assistant"
      assert proposed =~ "<!-- [+:B<#{c.uid}>] -->"
      assert html =~ ~s(data-highlight="[&quot;#{c.uid}&quot;]")

      html = view |> element(~s(button[phx-value-version="before"])) |> render_click()
      before_key = frame_key(html)
      assert before_key != proposed_key
      assert {:ok, before} = Brando.LivePreview.get_cache(before_key)
      refute before =~ "Written in the assistant"
      assert html =~ ~s(data-highlight="[]")

      html = view |> element(~s(nav button[phx-value-key="new:example_hotel"])) |> render_click()
      assert html =~ "This page has not been created yet"

      # Another entry starts on its content type's default view.
      view |> element(~s(button[phx-value-version="proposed"])) |> render_click()
      html = view |> element(~s(button[phx-value-target="blocks"])) |> render_click()
      new_key = frame_key(html)
      assert {:ok, created} = Brando.LivePreview.get_cache(new_key)
      assert created =~ "Example Hotel"

      view |> element("button", "All changes") |> render_click()
      assert has_element?(view, ".assistant-cards")
      assert length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks) == 3
    end

    # Each render reloads the frame and resets its scroll; the run's proposal
    # event renders it when the proposal changes.
    @tag :capture_log
    test "a tool result does not render the open preview again", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      key = view |> element(~s(button[phx-value-target="blocks"])) |> render_click() |> frame_key()

      content = Jason.encode!(%{results: []})
      fields = %{role: "tool", tool_call_id: "call-1", tool_name: "search", content: content}
      message = Brando.Repo.insert!(struct(Agent.Message, Map.put(fields, :conversation_id, c.conversation.id)))
      send(view.pid, {:agent, c.conversation.id, {:message, message}})

      assert frame_key(render(view)) == key
    end

    # Until that event, the frame can show an entry the new proposal left out.
    @tag :capture_log
    test "sharing a page the proposal no longer holds closes the preview", %{conn: conn, current_user: user} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      view |> element(~s(button[phx-value-target="blocks"])) |> render_click()

      {:ok, other} =
        [%Brando.Content.Proposals.SetFields{target: {Page, c.naming.id}, fields: %{uri: "naming-renamed"}}]
        |> Brando.Content.Proposals.propose(user, conversation_id: c.conversation.id)

      c.conversation |> Ecto.Changeset.change(proposal_id: other.id) |> Brando.Repo.update!()
      content = Jason.encode!(%{proposal_id: other.id, version: 1, problems: []})
      fields = %{role: "tool", tool_call_id: "call-1", tool_name: "prepare_proposal", content: content}
      message = Brando.Repo.insert!(struct(Agent.Message, Map.put(fields, :conversation_id, c.conversation.id)))
      send(view.pid, {:agent, c.conversation.id, {:message, message}})

      view |> element(~s(button[phx-click="share_page"])) |> render_click()
      refute has_element?(view, ~s(button[phx-click="share_page"]))
    end

    # A proposal refused at review leaves none on screen; a click sent before
    # the page took the button away still arrives.
    @tag :capture_log
    test "sharing a page once the proposal is refused closes the preview", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      view |> element(~s(button[phx-value-target="blocks"])) |> render_click()

      # As an earlier version stored it: a content type outside the catalogue.
      record = Brando.Repo.get!(Brando.Content.Proposals.Record, c.proposal.id)
      [created | rest] = record.operations
      fields = %{"label" => "Planted", "key" => "planted", "language" => "en"}
      crafted = %{created | "content_type" => "Brando.Sites.GlobalSet", "fields" => fields}
      record |> Ecto.Changeset.change(operations: [crafted | rest]) |> Brando.Repo.update!()

      content = Jason.encode!(%{proposal_id: c.proposal.id, version: 1, problems: []})
      fields = %{role: "tool", tool_call_id: "call-1", tool_name: "prepare_proposal", content: content}
      message = Brando.Repo.insert!(struct(Agent.Message, Map.put(fields, :conversation_id, c.conversation.id)))
      send(view.pid, {:agent, c.conversation.id, {:message, message}})
      assert has_element?(view, "#assistant-unloadable")

      render_click(view, "share_page", %{})
      assert :sys.get_state(view.pid).socket.assigns.preview == nil
    end

    defp open_blocks_preview(view, c) do
      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      view |> element(~s(button[phx-value-target="blocks"])) |> render_click()
    end

    defp share_page(view) do
      view |> element(~s(button[phx-click="share_page"])) |> render_click()
      assert has_element?(view, "#assistant-page-link")
    end

    # A click sent before the page's last patch reached the browser arrives
    # after the preview or its proposal is gone.
    @tag :capture_log
    test "a share click after the preview closed leaves the page working", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      open_blocks_preview(view, c)
      view |> element("button", "All changes") |> render_click()

      render_click(view, "share_page", %{})
      assert has_element?(view, ".assistant-cards")
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "another conversation opens without the last one's preview", %{conn: conn, current_user: user} = c do
      {:ok, other} = Agent.start_conversation(user)
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      for path <- ["/admin/assistant/#{other.id}", "/admin/assistant"] do
        render_patch(view, "/admin/assistant/#{c.conversation.id}")
        open_blocks_preview(view, c)
        render_patch(view, path)

        render_click(view, "share_page", %{})
        assert render(view) =~ "No proposal yet"
        refute has_element?(view, "#assistant-page-link")
      end
    end

    # The links made in one conversation do not show in the next one's
    # proposal, nor does its preview.
    @tag :capture_log
    test "another conversation's proposal shows without the last one's links", %{conn: conn, current_user: user} = c do
      {:ok, other} = Agent.start_conversation(user)

      {:ok, proposal} =
        [%Brando.Content.Proposals.SetFields{target: {Page, c.identity.id}, fields: %{uri: "identity-renamed"}}]
        |> Brando.Content.Proposals.propose(user, conversation_id: other.id)

      other |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      render_click(view, "share_review", %{"keys" => ["Brando.Pages.Page:#{c.identity.id}"]})
      assert has_element?(view, "#assistant-review-link")
      open_blocks_preview(view, c)
      share_page(view)

      render_patch(view, "/admin/assistant/#{other.id}")
      assert has_element?(view, "#proposal-#{proposal.id}")
      refute has_element?(view, ".assistant-preview")
      refute has_element?(view, "#assistant-review-link")
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "a discarded proposal makes no page link", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      open_blocks_preview(view, c)
      view |> element(~s(button[phx-click="cancel_proposal"])) |> render_click()

      refute has_element?(view, ~s(button[phx-click="share_page"]))
      render_click(view, "share_page", %{})
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "a proposal discarded in another tab makes no page link", %{conn: conn, current_user: user} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      key = view |> open_blocks_preview(c) |> frame_key()
      :ok = Brando.Content.Proposals.cancel(c.proposal.id, user)

      view |> element(~s(button[phx-click="share_page"])) |> render_click()
      refute has_element?(view, "#assistant-page-link")
      refute has_element?(view, ~s(button[phx-click="share_page"]))
      assert frame_key(render(view)) == key
    end

    # Only a changed proposal renders the frame again: a retry after any
    # other failure keeps its scroll and a tab opened from it.
    @tag :capture_log
    test "a share that fails for another reason leaves the open preview", %{conn: conn, current_user: user} = c do
      release = Path.join(System.tmp_dir!(), "brando-assistant-share-#{System.unique_integer([:positive])}")
      File.mkdir_p!(release)
      on_exit(fn -> File.rm_rf(release) end)

      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      key = view |> open_blocks_preview(c) |> frame_key()

      put_test_env(:release_static_path, release)
      Brando.endpoint().subscribe("user:#{user.id}")
      view |> element(~s(button[phx-click="share_page"])) |> render_click()

      # Said in the editor's words, not as the reason's name, with what to do:
      # the release has no build to pin
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error, payload: message}}
      refute message =~ "no_frontend_assets"
      assert message =~ "pnpm build"
      assert frame_key(render(view)) == key
      assert has_element?(view, ~s(button[phx-click="share_page"]))
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "an expired proposal offers neither Leave out nor a page link", %{conn: conn} = c do
      {:ok, fresh, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      assert has_element?(fresh, ~s(button[phx-click="leave_out"]))

      past = DateTime.add(DateTime.utc_now(), -60, :second)

      Brando.Repo.update_all(from(r in Brando.Content.Proposals.Record, where: r.id == ^c.proposal.id),
        set: [expires_at: past]
      )

      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      refute has_element?(view, ~s(button[phx-click="leave_out"]))

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      refute has_element?(view, ~s(button[phx-click="share_page"]))
    end

    # A reason is not always an atom or a message: the asset capture names a
    # file it could not read in a tuple, and a stored preview's insert returns
    # a changeset.
    @tag :capture_log
    test "a share refused with a reason of any shape leaves the page working", %{conn: conn, current_user: user} = c do
      release = Path.join(System.tmp_dir!(), "brando-assistant-share-#{System.unique_integer([:positive])}")
      File.mkdir_p!(release)
      on_exit(fn -> File.rm_rf(release) end)
      # A link to itself: the capture cannot read it.
      File.ln_s!("loop.js", Path.join(release, "loop.js"))

      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      key = view |> open_blocks_preview(c) |> frame_key()

      put_test_env(:release_static_path, release)
      Brando.endpoint().subscribe("user:#{user.id}")

      {_, log} =
        ExUnit.CaptureLog.with_log(fn -> view |> element(~s(button[phx-click="share_page"])) |> render_click() end)

      # The capture's tuple reached the page, which logged it.
      assert log =~ "asset_file_stat_failed"
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error, payload: message}}
      refute message =~ "asset_file_stat_failed"
      assert frame_key(render(view)) == key
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "discarding the proposal takes its page link away", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      open_blocks_preview(view, c)
      share_page(view)

      view |> element(~s(button[phx-click="cancel_proposal"])) |> render_click()
      refute has_element?(view, "#assistant-page-link")
    end

    # A run the page could not hear from stands in for its proposal event.
    @tag :capture_log
    test "a finished run's proposal renders the open preview again", %{conn: conn, current_user: user} = c do
      run = remote_run(c.conversation, %{})
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      key = view |> open_blocks_preview(c) |> frame_key()
      share_page(view)

      op = %Brando.Content.Proposals.InsertBlock{
        target: {Page, c.identity.id},
        module: c.text_module.id,
        texts: %{body: "<p>Written again</p>"}
      }

      {:ok, other} = Brando.Content.Proposals.propose([op], user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: other.id) |> Brando.Repo.update!()
      run |> Ecto.Changeset.change(status: "completed", finished_at: DateTime.utc_now()) |> Brando.Repo.update!()

      send(view.pid, :check_run)
      new_key = frame_key(render(view))
      assert new_key != key
      assert {:ok, html} = Brando.LivePreview.get_cache(new_key)
      assert html =~ "Written again"
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "a finished run without a new proposal leaves the open preview", %{conn: conn} = c do
      run = remote_run(c.conversation, %{})
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      key = view |> open_blocks_preview(c) |> frame_key()
      share_page(view)

      run |> Ecto.Changeset.change(status: "completed", finished_at: DateTime.utc_now()) |> Brando.Repo.update!()

      send(view.pid, :check_run)
      assert frame_key(render(view)) == key
      assert has_element?(view, "#assistant-page-link")
    end

    # Leaving a change out in another tab points the conversation at the
    # refined proposal; a refused share shows that one.
    @tag :capture_log
    test "a share refused for a proposal refined in another tab shows the refined one", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      open_blocks_preview(view, c)

      {:ok, refined} = Brando.Content.Proposals.leave_out(c.proposal.id, c.proposal.version, [0], c.current_user)
      c.conversation |> Ecto.Changeset.change(proposal_id: refined.id) |> Brando.Repo.update!()

      Brando.endpoint().subscribe("user:#{c.current_user.id}")
      view |> element(~s(button[phx-click="share_page"])) |> render_click()
      assert_receive %Phoenix.Socket.Broadcast{event: "toast", payload: %{level: :error}}
      assert has_element?(view, "#proposal-#{refined.id}")
      refute has_element?(view, "#assistant-page-link")
      assert {:ok, html} = view |> render() |> frame_key() |> Brando.LivePreview.get_cache()
      assert html =~ "Written in the assistant"
    end

    # A link shows the page as it was rendered when it was made: it goes when
    # the frame is rendered again or closed.
    @tag :capture_log
    test "a page link goes with the frame it was made for", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      open_blocks_preview(view, c)
      share_page(view)

      # The viewport and the highlights do not render the frame again.
      view |> element(~s(button[phx-value-viewport="mobile"])) |> render_click()
      view |> element(~s(input[phx-click="toggle_highlight"])) |> render_click()
      assert has_element?(view, "#assistant-page-link")

      view |> element(~s(button[phx-value-version="before"])) |> render_click()
      refute has_element?(view, "#assistant-page-link")
      view |> element(~s(button[phx-value-version="proposed"])) |> render_click()
      refute has_element?(view, "#assistant-page-link")

      share_page(view)
      view |> element(~s(nav button[phx-value-key="new:example_hotel"])) |> render_click()
      refute has_element?(view, "#assistant-page-link")

      view |> element(~s(nav button[phx-value-key="Brando.Pages.Page:#{c.identity.id}"])) |> render_click()
      view |> element(~s(button[phx-value-target="blocks"])) |> render_click()
      share_page(view)
      view |> element("button", "All changes") |> render_click()
      open_blocks_preview(view, c)
      refute has_element?(view, "#assistant-page-link")
    end

    @tag :capture_log
    test "a review link opens on an entry's page preview with ?preview", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")
      view |> element("button", "Share for review") |> render_click()
      identity = "Brando.Pages.Page:#{c.identity.id}"
      view |> form(".assistant-share-choice", %{"keys" => ["new:example_hotel", identity]}) |> render_submit()
      [link] = view |> render() |> Floki.parse_document!() |> Floki.attribute("#assistant-review-link", "value")
      path = URI.parse(link).path

      colleague = Brando.Factory.insert(:random_user, config: %Brando.Users.UserConfig{})
      colleague_conn = log_in_user(build_conn(), colleague)

      # A bare `?preview` opens the first entry with a page preview.
      {:ok, shared, _} = live(colleague_conn, path <> "?preview")

      assert has_element?(
               shared,
               ~s(.assistant-preview-tabs button[aria-current="true"][phx-value-key="new:example_hotel"])
             )

      {:ok, shared, _} = live(colleague_conn, path <> "?preview=#{identity}")
      assert has_element?(shared, ~s(.assistant-preview-tabs button[aria-current="true"][phx-value-key="#{identity}"]))

      # Another entry's tab replaces the address; closing takes the entry away.
      shared |> element(~s(.assistant-preview-tabs button[phx-value-key="new:example_hotel"])) |> render_click()
      assert_patch(shared, path <> "?preview=new:example_hotel")
      shared |> element("button", "All changes") |> render_click()
      assert_patch(shared, path)
      assert has_element?(shared, ".assistant-cards")
      refute has_element?(shared, "button.assistant-apply")
    end

    # A conversation's preview has no address of its own.
    @tag :capture_log
    test "a conversation's preview opens and closes in place", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant/#{c.conversation.id}")

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      assert has_element?(view, ".assistant-preview")
      view |> element("button", "All changes") |> render_click()
      refute has_element?(view, ".assistant-preview")
      refute_patched(view)
    end
  end

  describe "child block changes" do
    setup %{current_user: user} = c do
      c = Brando.ProposalFixtures.multi_context(c)
      [alpha, beta, gamma] = c.child_uids
      target = {Page, c.work.id}

      ops = [
        %Brando.Content.Proposals.SetBlockValues{target: target, block_uid: beta, values: %{size: "50"}},
        %Brando.Content.Proposals.MoveBlock{target: target, block_uid: gamma, placement: {:after, beta}},
        %Brando.Content.Proposals.DeleteBlock{target: target, block_uid: alpha}
      ]

      {:ok, conversation} = Agent.start_conversation(user)
      {:ok, proposal} = Brando.Content.Proposals.propose(ops, user, conversation_id: conversation.id)
      conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()
      Map.put(c, :conversation, conversation)
    end

    test "the review names each entry, shows values before and after, moves and removals", %{conn: conn} = c do
      {:ok, view, html} = live(conn, "/admin/assistant/#{c.conversation.id}")

      assert html =~ "Ready for your review"
      assert has_element?(view, ".assistant-counts", "1 moved block")
      assert has_element?(view, ".assistant-counts", "1 deletion")

      assert html =~ "Change settings of “Project” · 2 of 3 in “Projects” · Beta"
      assert has_element?(view, ".assistant-fields dt", "Size")
      assert has_element?(view, ".assistant-fields del", "Full (100)")
      assert has_element?(view, ".assistant-fields ins", "Half (50)")

      assert html =~ "New order in “Projects”"
      assert has_element?(view, ".assistant-order li:nth-child(2).is-moved", "Gamma")
      assert has_element?(view, ".assistant-order li:nth-child(1)", "Beta")
      assert has_element?(view, ".assistant-order li:nth-child(1) .assistant-order-value.is-changed", "Size: Half (50)")

      assert has_element?(view, ".assistant-change-title.is-removal", "Remove “Project” · 1 of 3 in “Projects” · Alpha")
      # The removed entry's video identifies it.
      assert has_element?(view, ".assistant-thumb.is-video")

      view |> element("button.assistant-apply") |> render_click()
      eventually(view, &(&1 =~ "Applied"))

      [_, multi] = Catalog.load!(Page, c.work.id, c.current_user).entry_blocks
      assert Enum.map(multi.block.children, & &1.uid) == tl(c.child_uids)
    end

    test "switching a ref off is reviewed with the block it belongs to", %{conn: conn} = c do
      [alpha | _] = c.child_uids

      op = %Brando.Content.Proposals.SetBlockActive{
        target: {Page, c.work.id},
        block_uid: alpha,
        ref: "clip",
        active: false
      }

      {:ok, proposal} = Brando.Content.Proposals.propose([op], c.current_user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")

      assert has_element?(
               view,
               ".assistant-change-title.is-removal",
               "Turn off Clip in “Project” · 1 of 3 in “Projects” · Alpha"
             )

      assert has_element?(view, ".assistant-placement", "It is kept, but not shown on the page.")
      assert has_element?(view, ".assistant-thumb.is-video")
    end

    test "settings, details and copies are reviewed", %{conn: conn} = c do
      [alpha | _] = c.child_uids
      target = {Page, c.work.id}

      ops = [
        %Brando.Content.Proposals.SetRefConfig{target: target, block_uid: alpha, ref: "clip", config: %{autoplay: true}},
        %Brando.Content.Proposals.SetBlockDetails{target: target, block_uid: alpha, anchor: "alpha"},
        %Brando.Content.Proposals.CopyBlock{target: target, block_uid: alpha}
      ]

      {:ok, proposal} = Brando.Content.Proposals.propose(ops, c.current_user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")

      assert has_element?(
               view,
               ".assistant-change-title",
               "Change Clip settings in “Project” · 1 of 3 in “Projects” · Alpha"
             )

      assert has_element?(view, ".assistant-fields ins", "true")
      assert has_element?(view, ".assistant-change-title", "Change the details of “Project”")
      assert has_element?(view, ".assistant-order li:last-child .assistant-order-mark", "Copy")
    end

    test "a change is left out, and the conversation says so", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      assert has_element?(view, ".assistant-eyebrow", "version 1")

      view |> element(~s(button.assistant-leave-out[phx-value-operations="0"])) |> render_click()

      assert has_element?(view, ".assistant-eyebrow", "version 2")
      refute render(view) =~ "Change settings of “Project” · 2 of 3"
      assert has_element?(view, ".assistant-bubble", "Left out of the proposal: “Project” · 2 of 3 in “Projects” · Beta")

      # The rest is still there, and an order has no leave-out button.
      assert has_element?(view, ".assistant-order")
      assert has_element?(view, ".assistant-change-title.is-removal")
    end

    test "applied changes can be undone", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      view |> element("button.assistant-apply") |> render_click()
      assert has_element?(view, "button.assistant-undo")

      view |> element("button.assistant-undo") |> render_click()
      assert has_element?(view, "h2", "Undone")
      refute has_element?(view, "button.assistant-undo")
      assert length(Catalog.load!(Page, c.work.id, c.current_user).entry_blocks) == 2
      [_, multi] = Catalog.load!(Page, c.work.id, c.current_user).entry_blocks
      assert Enum.map(multi.block.children, & &1.uid) == c.child_uids
    end

    test "a review link opens the proposal read-only for a colleague", %{conn: conn} = c do
      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      view |> element("button", "Share for review") |> render_click()
      [link] = view |> render() |> Floki.parse_document!() |> Floki.attribute("#assistant-review-link", "value")
      path = URI.parse(link).path

      colleague = Brando.Factory.insert(:random_user, config: %Brando.Users.UserConfig{})
      {:ok, shared, html} = live(log_in_user(build_conn(), colleague), path)
      assert html =~ "Proposal for review"
      assert has_element?(shared, ".assistant-order")
      refute has_element?(shared, "button.assistant-apply")
      refute has_element?(shared, ".assistant-leave-out")
      refute has_element?(shared, "#assistant-composer")

      assert {:error, {:live_redirect, %{to: "/admin/assistant"}}} =
               live(log_in_user(build_conn(), colleague), "/admin/assistant/shared/nope")
    end

    test "a new entry can be published as it is applied", %{conn: conn} = c do
      ops = [
        %Brando.Content.Proposals.CreateEntry{
          schema: Page,
          ref: "news",
          fields: %{title: "News", uri: "news", language: "en", template: "default.html"}
        }
      ]

      {:ok, proposal} = Brando.Content.Proposals.propose(ops, c.current_user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      view |> element(~s(.assistant-publish input[phx-value-key="new:news"])) |> render_click()
      view |> element("button.assistant-apply") |> render_click()
      assert has_element?(view, ".assistant-receipt [data-testid=assistant-receipt-badge]", "Published")
      assert Brando.Repo.get_by!(Page, uri: "news").status == :published
    end

    test "an entry with placeholders lists them and stays a draft", %{conn: conn} = c do
      ops = [
        %Brando.Content.Proposals.CreateEntry{
          schema: Page,
          ref: "news",
          fields: %{
            title: "News",
            uri: "news",
            language: "en",
            template: "default.html",
            meta_description: "Opened in [[year]]"
          }
        }
      ]

      {:ok, proposal} = Brando.Content.Proposals.propose(ops, c.current_user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      assert has_element?(view, ".assistant-placeholders", "1 place needs your input")
      assert has_element?(view, ".assistant-placeholders mark", "year")
      assert has_element?(view, ~s(.assistant-publish input[phx-value-key="new:news"][disabled]))

      # Even if it was ticked before, it is applied as a draft.
      render_click(view, "toggle_publish", %{"key" => "new:news"})
      view |> element("button.assistant-apply") |> render_click()
      assert Brando.Repo.get_by!(Page, uri: "news").status == :draft
    end

    test "a review link can show some of the entries", %{conn: conn} = c do
      ops = [
        %Brando.Content.Proposals.SetFields{target: {Page, c.work.id}, fields: %{title: "Work, renamed"}},
        %Brando.Content.Proposals.CreateEntry{
          schema: Page,
          ref: "news",
          fields: %{title: "News", uri: "news", language: "en", template: "default.html"}
        }
      ]

      {:ok, proposal} = Brando.Content.Proposals.propose(ops, c.current_user, conversation_id: c.conversation.id)
      c.conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()

      {:ok, view, _html} = live(conn, "/admin/assistant/#{c.conversation.id}")
      view |> element("button", "Share for review") |> render_click()
      assert has_element?(view, ".assistant-share-choice input[value='new:news'][checked]")

      view |> form(".assistant-share-choice", %{"keys" => ["new:news"]}) |> render_submit()
      [link] = view |> render() |> Floki.parse_document!() |> Floki.attribute("#assistant-review-link", "value")

      colleague = Brando.Factory.insert(:random_user, config: %Brando.Users.UserConfig{})
      {:ok, shared, _html} = live(log_in_user(build_conn(), colleague), URI.parse(link).path)
      assert has_element?(shared, ".assistant-card", "News")
      refute has_element?(shared, ".assistant-card", "Work, renamed")
    end
  end

  describe "from connected tools" do
    # As BrandoMCP calls the tools: the user, no conversation, and the client.
    defp mcp_proposal(c, user, headings \\ ["From Claude"]) do
      context = %Brando.Content.Proposals.Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

      ops =
        for heading <- List.wrap(headings) do
          %{
            "op" => "insert_block",
            "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
            "module" => "local:#{c.text_module.id}",
            "texts" => %{"body" => "<p>#{heading}</p>"}
          }
        end

      summary = Enum.join(List.wrap(headings), ", ")

      {:ok, %{proposal_id: id}} =
        Brando.Content.Proposals.Tools.call("prepare_proposal", %{"summary" => summary, "operations" => ops}, context)

      id
    end

    defp blocks(c), do: length(Catalog.load!(Page, c.identity.id, c.current_user).entry_blocks)

    # Its preview opens on the default view, which fails (see test_helper.exs)
    @tag :capture_log
    test "the Assistant counts them, lists them and applies one after review", %{conn: conn} = c do
      {:ok, view, _} = live(conn, "/admin/assistant")
      refute has_element?(view, ".assistant-connected-link")

      id = mcp_proposal(c, c.current_user)
      {:ok, view, _} = live(conn, "/admin/assistant")
      assert has_element?(view, ".assistant-connected-link .assistant-count", "1")

      view |> element(".assistant-connected-link") |> render_click()
      assert_patch(view, "/admin/assistant/connected")
      assert has_element?(view, "h2", "Choose a proposal")
      assert has_element?(view, ~s(#assistant-connected-list a[data-proposal-id="#{id}"]), "From Claude Code via MCP")
      assert has_element?(view, "#assistant-connected-list [data-testid=assistant-state-waiting]", "Waiting for review")
      refute has_element?(view, "#assistant-composer")

      view |> element(~s(#assistant-connected-list a[data-proposal-id="#{id}"])) |> render_click()
      assert_patch(view, "/admin/assistant/connected/#{id}")
      assert has_element?(view, "#assistant-origin .ai-proposal-label", "From Claude Code via MCP")
      assert has_element?(view, "h2", "Ready for your review")
      assert render(view) =~ "From Claude"
      # Adjusting is a conversation with the Assistant; this one is changed in the tool.
      refute has_element?(view, ".assistant-apply-bar button", "Adjust")

      view
      |> element(~s(button.assistant-card-preview[phx-value-key="Brando.Pages.Page:#{c.identity.id}"]))
      |> render_click()

      assert has_element?(view, ".assistant-preview")
      view |> element("button", "All changes") |> render_click()

      assert blocks(c) == 3
      view |> element("button.assistant-apply") |> render_click()
      assert has_element?(view, "h2", "Applied")
      assert blocks(c) == 4
      assert has_element?(view, "#assistant-connected-list [data-testid=assistant-state-applied]", "Applied")

      # Nothing waits now; the applied one stays listed.
      {:ok, view, _} = live(conn, "/admin/assistant")
      assert has_element?(view, ".assistant-connected-link")
      refute has_element?(view, ".assistant-connected-link .assistant-count")

      [event] = Brando.Repo.all(from(e in Brando.Activity.Event, where: e.schema == "Elixir.Brando.Pages.Page"))
      assert {event.source, event.details["client"]} == {:mcp, "Claude Code"}
    end

    # Brando.Content.Proposals.AutoApply marks the proposal with its connection
    test "lists one its connection applied without review as applied automatically", %{conn: conn} = c do
      id = mcp_proposal(c, c.current_user)

      Brando.Repo.update_all(from(r in Brando.Content.Proposals.Record, where: r.id == ^id),
        set: [status: "applied", auto_applied_grant_id: 1]
      )

      {:ok, view, _} = live(conn, "/admin/assistant/connected")

      assert has_element?(
               view,
               "#assistant-connected-list [data-testid=assistant-state-auto_applied]",
               "Applied automatically"
             )
    end

    test "says why a proposal was not applied without review", %{conn: conn} = c do
      id = mcp_proposal(c, c.current_user)
      reason = "It was not applied automatically: this connection is not set to apply unpublished translations."

      Brando.Repo.update_all(from(r in Brando.Content.Proposals.Record, where: r.id == ^id),
        set: [auto_apply_reason: reason]
      )

      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{id}")
      assert has_element?(view, "#assistant-auto-apply-reason", reason)
    end

    # A tool links straight to the page it changed: `prepare_proposal`'s
    # `preview_url`. The preview opens on the default view, which fails here.
    @tag :capture_log
    test "?preview opens the first entry's page preview, and closing it patches the address", %{conn: conn} = c do
      id = mcp_proposal(c, c.current_user)
      key = "Brando.Pages.Page:#{c.identity.id}"
      path = "/admin/assistant/connected/#{id}"

      # The first render shows the preview without rendering the page; the
      # connected one renders it once.
      {:ok, view, html} = live(conn, path <> "?preview")
      assert html =~ "assistant-preview-title"
      refute html =~ "assistant-preview-frame-"
      assert has_element?(view, ".assistant-preview")
      refute has_element?(view, ".assistant-cards")
      assert has_element?(view, ~s(.assistant-preview-tabs button[aria-current="true"][phx-value-key="#{key}"]))
      # The defaults the card's Preview button opens with.
      assert has_element?(view, ~s(button[phx-value-version="proposed"][aria-pressed="true"]))
      assert has_element?(view, ~s(button[phx-value-viewport="desktop"][aria-pressed="true"]))
      assert render(view) =~ "The page could not be rendered"

      view |> element("button", "All changes") |> render_click()
      assert_patch(view, path)
      assert has_element?(view, ".assistant-cards")
      refute has_element?(view, ".assistant-preview")

      # The card's Preview puts the entry in the address, so back closes it.
      view |> element(~s(button.assistant-card-preview[phx-value-key="#{key}"])) |> render_click()
      assert_patch(view, path <> "?preview=#{key}")
      assert has_element?(view, ~s(.assistant-preview-tabs button[aria-current="true"][phx-value-key="#{key}"]))

      # Back: the address without the entry shows the review again.
      assert render_patch(view, path) =~ "assistant-cards"
      refute has_element?(view, ".assistant-preview")
    end

    test "?preview naming an entry the proposal does not have shows the review", %{conn: conn} = c do
      id = mcp_proposal(c, c.current_user)

      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{id}?preview=Brando.Pages.Page:0")
      assert has_element?(view, ".assistant-cards")
      refute has_element?(view, ".assistant-preview")
    end

    @tag :capture_log
    test "?preview does not open the preview of an applied proposal", %{conn: conn} = c do
      id = mcp_proposal(c, c.current_user)
      {:ok, proposal} = Brando.Content.Proposals.get(id, c.current_user)
      {:ok, _} = Brando.Content.Proposals.approve(id, proposal.version, c.current_user)
      {:ok, _} = Brando.Content.Proposals.apply(id, proposal.version, c.current_user)

      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{id}?preview")
      assert has_element?(view, "h2", "Applied")
      refute has_element?(view, ".assistant-preview")
    end

    test "one is rejected, and a change can be left out of another", %{conn: conn} = c do
      rejected = mcp_proposal(c, c.current_user, "Rejected")
      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{rejected}")
      view |> element(~s(button[phx-click="cancel_proposal"])) |> render_click()
      assert has_element?(view, "h2", "Discarded")
      refute has_element?(view, ~s(#assistant-connected-list a[data-proposal-id="#{rejected}"]))
      assert has_element?(view, ".assistant-connected-empty")
      assert Brando.Content.Proposals.count_external(c.current_user) == 0
      assert blocks(c) == 3

      kept = mcp_proposal(c, c.current_user, ["Kept", "Left out"])
      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{kept}")
      assert has_element?(view, ".assistant-eyebrow", "version 1")
      view |> element(~s(button.assistant-leave-out[phx-value-operations="1"])) |> render_click()

      [%{id: refined, version: 2}] = Brando.Content.Proposals.list_external(c.current_user)
      assert_patch(view, "/admin/assistant/connected/#{refined}")
      assert has_element?(view, ".assistant-eyebrow", "version 2")
      assert has_element?(view, "#assistant-origin", "From Claude Code via MCP")
      assert has_element?(view, ".assistant-changes", "Kept")
      refute has_element?(view, ".assistant-changes", "Left out")
    end

    test "another user's proposal is not shown, and the conversation's stay in their conversation", %{conn: conn} = c do
      other = Brando.Factory.insert(:random_user)
      id = mcp_proposal(c, other)

      {:ok, view, _} = live(conn, "/admin/assistant/connected/#{id}")
      refute has_element?(view, "#assistant-connected-list")
      refute has_element?(view, "#assistant-origin")
      refute has_element?(view, "button.assistant-apply")
      assert has_element?(view, ".assistant-feedback.is-error, .assistant-empty")

      {:ok, conversation} = Agent.start_conversation(c.current_user)

      {:ok, proposal} =
        Brando.Content.Proposals.propose(
          [%Brando.Content.Proposals.SetFields{target: {Page, c.identity.id}, fields: %{title: "Renamed"}}],
          c.current_user,
          conversation_id: conversation.id
        )

      assert {:error, {:live_redirect, %{to: path}}} = live(conn, "/admin/assistant/connected/#{proposal.id}")
      assert path == "/admin/assistant/#{conversation.id}"
    end

    test "users without the assistant permission cannot open them", c do
      put_test_env(:authorization_mode, :groups)
      {:ok, _} = Brando.Authorization.Migration.run()
      alias Brando.Authorization.{Catalog, Groups, Scope}
      editor = Brando.Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
      scope = Scope.standalone(c.current_user)

      {:ok, group} =
        Groups.create(scope, %{name: "Page editors"}, [
          Catalog.get(:access, :backend).key,
          Catalog.get(:read, Page).key,
          Catalog.get(:update, Page).key
        ])

      {:ok, :ok} = Groups.add_member(scope, group.id, editor.id)
      mcp_proposal(c, editor)
      conn = log_in_user(build_conn(), editor)

      assert {:error, {:redirect, %{to: "/admin/access-denied"}}} = live(conn, "/admin/assistant/connected")
      refute Enum.any?(menu_items(editor), &(&1.url == "/admin/assistant"))
    end

    test "without a model, the Assistant is in the menu while proposals wait", c do
      Application.delete_env(:brando, Brando.AI)
      refute Enum.any?(menu_items(c.current_user), &(&1.url == "/admin/assistant"))

      id = mcp_proposal(c, c.current_user)
      assert Enum.any?(menu_items(c.current_user), &(&1.url == "/admin/assistant"))

      :ok = Brando.Content.Proposals.cancel(id, c.current_user)
      refute Enum.any?(menu_items(c.current_user), &(&1.url == "/admin/assistant"))
    end

    defp menu_items(user) do
      for section <- BrandoAdmin.Menu.get_menu(user), item <- section.items, do: item
    end
  end
end
