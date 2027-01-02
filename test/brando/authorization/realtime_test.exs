defmodule Brando.Authorization.RealtimeTest do
  # Not async: its lobby tests wait for the presence tracker's join, which
  # never arrived when the module ran async
  use Brando.ConnCase
  import Phoenix.ChannelTest
  alias Brando.Authorization.{Boundary, Groups, Migration, Preview, Realtime, Scope}
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Users

  setup do
    put_test_env(:authorization_mode, :groups)
    put_test_env(:tenancy_mode, :none)
    Boundary.put_scope(nil)
    Brando.Tenant.put_prefix(nil)
    owner = Factory.insert(:random_user, role: :superuser, avatar: nil)
    editor = Factory.insert(:random_user, role: :editor, avatar: nil)
    outsider = Factory.insert(:random_user, role: :user, avatar: nil)
    page = Factory.insert(:page, status: :draft)
    {:ok, _} = Migration.run()
    scope = Scope.standalone(editor)
    key = "AUTH-PREVIEW-#{Ecto.UUID.generate()}"
    changeset = Ecto.Changeset.change(page)
    assert :ok = Boundary.with_scope(scope, fn -> Preview.register(key, changeset) end)
    Brando.LivePreview.store_cache(key, "<html><body><main>Private draft</main></body></html>")

    on_exit(fn ->
      Boundary.put_scope(nil)
      Brando.LivePreview.cleanup_cache(key)
    end)

    %{owner: owner, editor: editor, outsider: outsider, page: page, scope: scope, key: key, changeset: changeset}
  end

  test "only the creator can read an unsaved preview, with no browser caching", c do
    conn = preview_conn(c.editor, c.key)
    assert conn.status == 200
    assert conn.resp_body =~ "Private draft"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    for user <- [c.owner, c.outsider] do
      conn = preview_conn(user, c.key)
      assert conn.status == 403
      refute conn.resp_body =~ "Private draft"
    end

    assert preview_conn(c.editor, "unknown").status == 403

    assert build_conn(:get, "/__livepreview")
           |> init_test_session(%{})
           |> Brando.Plug.LivePreview.call([])
           |> Map.get(:status) == 403
  end

  test "preview reads reload both authority and the target record", c do
    {:ok, groups} = Groups.list(Scope.standalone(c.owner))
    group = Enum.find(groups, &(&1.preset == :editor))
    {:ok, :ok} = Groups.remove_member(Scope.standalone(c.owner), group.id, c.editor.id)
    assert preview_conn(c.editor, c.key).status == 403
    assert {:error, :forbidden} = Preview.authorize(c.key, c.editor.id)
  end

  test "deleting a previewed entry closes access to its cached draft", c do
    Repo.update!(Ecto.Changeset.change(c.page, deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)))
    assert {:error, :forbidden} = Preview.authorize(c.key, c.editor.id)
  end

  test "another form, actor, or absent scope cannot overwrite a preview", c do
    other = Factory.insert(:page, status: :draft)
    assert {:error, :forbidden} = Preview.authorize_write(c.key, c.changeset)
    assert {:error, :forbidden} = Brando.LivePreview.switch_target(Page, c.changeset, c.key, :listing)

    Boundary.with_scope(Scope.standalone(c.owner), fn ->
      assert {:error, :forbidden} = Preview.authorize_write(c.key, c.changeset)
    end)

    Boundary.with_scope(c.scope, fn ->
      assert :ok = Preview.authorize_write(c.key, c.changeset)
      assert {:error, :forbidden} = Preview.authorize_write(c.key, Ecto.Changeset.change(other))
      assert {:error, :forbidden} = Brando.LivePreview.update(Page, Ecto.Changeset.change(other), c.key)
      assert {:error, :forbidden} = Brando.LivePreview.switch_target(Page, Ecto.Changeset.change(other), c.key, :listing)
    end)

    assert {:ok, html} = Brando.LivePreview.get_cache(c.key)
    assert html =~ "Private draft"
  end

  test "disabled and deleted accounts cannot connect with existing signed socket tokens", c do
    for attrs <- [%{active: false}, %{deleted_at: ~U[2026-01-01 00:00:00Z]}] do
      Repo.update_all(from(user in Users.User, where: user.id == ^c.editor.id), set: [active: true])
      token = socket_token(c.editor)
      assert {:ok, _socket} = BrandoAdmin.AdminSocket.connect(%{"token" => token}, %Phoenix.Socket{})
      Repo.update!(Ecto.Changeset.change(c.editor, attrs))
      assert :error = BrandoAdmin.AdminSocket.connect(%{"token" => token}, %Phoenix.Socket{})
    end

    assert :error = BrandoAdmin.AdminSocket.connect(%{"token" => socket_token(c.outsider)}, %Phoenix.Socket{})
  end

  # As BrandoAdmin.AdminSocket.connect/2 assigns it, for a live session
  defp admin_socket(user, id) do
    session_id = Users.token_id(Users.generate_user_session_token(user))
    socket(BrandoAdmin.AdminSocket, id, %{user_id: user.id, session_id: session_id})
  end

  defp socket_token(user) do
    session = Users.generate_user_session_token(user)
    Users.build_socket_token(user, Users.token_id(session))
  end

  test "a late preview subscriber receives changes made since the iframe loaded", c do
    assert preview_conn(c.editor, c.key).resp_body =~ "Private draft"

    html = "<html><body><main>Recovered unsaved blocks</main></body></html>"
    Brando.LivePreview.store_cache(c.key, html)
    Brando.endpoint().broadcast("live_preview:#{c.key}", "rerender", %{html: html})

    socket = admin_socket(c.editor, "preview")
    assert {:ok, _, _} = subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}")
    assert_push "rerender", %{html: ^html}
  end

  test "an iframe that joins with the generation it was served gets no replay", c do
    conn = preview_conn(c.editor, c.key)
    version = Brando.LivePreview.page_state(c.key).generation
    assert conn.resp_body =~ ~s(data-version="#{version}")

    socket = admin_socket(c.editor, "preview")

    {:ok, _, _} =
      subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}", %{"version" => version})

    refute_push "rerender", _

    # A render it missed while away is replayed when it rejoins
    newer = "<html><body><main>Rendered while away</main></body></html>"
    Brando.LivePreview.store_cache(c.key, newer)
    socket = admin_socket(c.editor, "preview-rejoin")

    {:ok, _, _} =
      subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}", %{"version" => version})

    newer_version = version + 1
    assert_push "rerender", %{html: ^newer, v: ^newer_version}
  end

  test "an iframe missing block patches has the form render the page again", c do
    {:ok, html} = Brando.LivePreview.get_cache(c.key)
    version = Brando.LivePreview.page_state(c.key).generation
    Phoenix.PubSub.subscribe(Brando.pubsub(), Brando.LivePreview.form_topic(c.key))

    join = fn id, params ->
      subscribe_and_join(admin_socket(c.editor, id), BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}", params)
    end

    patch = %{uid: "B1", rendered_html: "<p>x</p>", has_children: false}
    Boundary.with_scope(c.scope, fn -> Brando.LivePreview.broadcast(c.key, "update_block", patch) end)

    {:ok, _, _} = join.("has-it", %{"version" => version, "patches" => 1})
    refute_push "rerender", _
    refute_received {:live_preview_patches_lost, _}

    # Missed it while away, or was served the cache again on reload
    {:ok, _, _} = join.("missed-it", %{"version" => version, "patches" => 0})
    refute_push "rerender", _
    assert_receive {:live_preview_patches_lost, key} when key == c.key

    # The replayed cache does not hold the patch either
    {:ok, _, _} = join.("older", %{"version" => version - 1, "patches" => 1})
    assert_push "rerender", %{html: ^html}
    assert_receive {:live_preview_patches_lost, _}

    # The same HTML rendered again after that patch (its edit undone) is a new
    # generation: a page still holding the patch is replayed the cache, and a
    # later patch counted 1 again is not mistaken for it
    Brando.LivePreview.store_cache(c.key, html)
    Boundary.with_scope(c.scope, fn -> Brando.LivePreview.broadcast(c.key, "update_block", patch) end)
    {:ok, _, _} = join.("undone", %{"version" => version, "patches" => 1})
    assert_push "rerender", %{html: ^html, v: v} when v == version + 1
    assert_receive {:live_preview_patches_lost, _}

    # Identical HTML with no patch since keeps its generation
    Brando.LivePreview.store_cache(c.key, html)
    assert Brando.LivePreview.page_state(c.key).generation == version + 2
    Brando.LivePreview.store_cache(c.key, html)
    assert Brando.LivePreview.page_state(c.key).generation == version + 2
  end

  test "a preview update reads the entry once to authorize itself", c do
    test = self()
    id = "preview-update-reads-#{System.unique_integer([:positive])}"
    source = Page.__schema__(:source)

    :telemetry.attach(
      id,
      [:brando_integration, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test and meta.source == source, do: send(test, :entry_read)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    # The test preview target picks its template by `key`
    changeset = Ecto.Changeset.change(Map.put(%{c.page | entry_blocks: []}, :key, "about"))

    Boundary.with_scope(c.scope, fn ->
      assert c.key == Brando.LivePreview.update(Page, changeset, c.key)
    end)

    assert_received :entry_read
    refute_received :entry_read
  end

  test "preview channels stop on revocation and recheck each outgoing update", c do
    socket = admin_socket(c.editor, "preview")
    {:ok, _, joined} = subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}")
    monitor = Process.monitor(joined.channel_pid)
    broadcast_from!(joined, "update", %{html: "Allowed draft"})
    assert_push "update", %{html: "Allowed draft"}
    Repo.update!(Ecto.Changeset.change(c.editor, active: false))
    broadcast_from!(joined, "update", %{html: "Forbidden draft"})
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    refute_push "update", %{html: "Forbidden draft"}

    assert {:error, %{reason: "forbidden"}} =
             subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}")
  end

  test "a permission-change broadcast closes an already joined preview", c do
    socket = admin_socket(c.editor, "preview")
    {:ok, _, joined} = subscribe_and_join(socket, BrandoAdmin.LivePreviewChannel, "live_preview:#{c.key}")
    monitor = Process.monitor(joined.channel_pid)
    {:ok, groups} = Groups.list(Scope.standalone(c.owner))
    group = Enum.find(groups, &(&1.preset == :editor))
    {:ok, :ok} = Groups.remove_member(Scope.standalone(c.owner), group.id, c.editor.id)
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
  end

  test "scope tokens are bound to the account and are rechecked after revocation", c do
    token = Realtime.token(c.scope)
    assert {:ok, scope} = Realtime.verify_scope(token, c.editor.id)
    assert scope == c.scope
    assert {:error, :forbidden} = Realtime.verify_scope(token, c.owner.id)
    assert {:error, :forbidden} = Realtime.verify_scope("forged", c.editor.id)
    Repo.update!(Ecto.Changeset.change(c.editor, active: false))
    assert {:error, :forbidden} = Realtime.verify_scope(token, c.editor.id)
  end

  test "lobby joins require signed scope and never forward raw presence diffs", c do
    Phoenix.PubSub.subscribe(Brando.pubsub(), "presence")
    socket = admin_socket(c.editor, "lobby")

    assert {:error, %{reason: "forbidden"}} =
             subscribe_and_join(socket, BrandoAdmin.LobbyChannel, "lobby", %{url: "/admin"})

    {:ok, _, joined} =
      subscribe_and_join(socket, BrandoAdmin.LobbyChannel, "lobby", %{url: "/admin", scope_token: Realtime.token(c.scope)})

    assert_receive {BrandoAdmin.Presence, {:presence, %{user_joined: _}}}
    broadcast_from!(joined, "presence_diff", %{joins: %{secret: "Other site activity"}})
    refute_push "presence_diff", _
    monitor = Process.monitor(joined.channel_pid)
    Repo.update!(Ecto.Changeset.change(c.editor, active: false))
    Phoenix.PubSub.broadcast(Brando.pubsub(), "brando:authorization", {:authorization_changed, :all})
    assert_receive {:DOWN, ^monitor, :process, _, :normal}
    assert_receive {BrandoAdmin.Presence, {:presence, %{user_left: _}}}
  end

  test "shareable previews require export as well as current edit access", c do
    assert :ok = Boundary.with_scope(c.scope, fn -> Preview.authorize_share(c.editor, c.changeset) end)
    assert {:error, :forbidden} = Preview.authorize_share(c.outsider, c.changeset)
    {:ok, groups} = Groups.list(Scope.standalone(c.owner))
    group = Enum.find(groups, &(&1.preset == :editor))
    keys = Enum.map(group.grants, & &1.permission_key) -- ["brando.pages.export"]
    {:ok, _} = Groups.update(Scope.standalone(c.owner), group.id, %{}, keys, group.lock_version)
    assert :ok = Preview.authorize(c.key, c.editor.id)
    assert {:error, :forbidden} = Boundary.with_scope(c.scope, fn -> Preview.authorize_share(c.editor, c.changeset) end)
  end

  describe "the legacy account directory with several sites" do
    setup do
      put_test_env(:authorization_mode, :legacy)
      put_test_env(:tenancy_mode, :multi)
      :ok
    end

    test "an account with no site sees only itself, and may still act on its own password screen", c do
      scope = Scope.installation(c.editor)

      assert Enum.map(Realtime.users(scope), & &1.id) == [c.editor.id]
      assert Realtime.authorize_scope(scope) == :ok
    end

    test "a superuser's installation directory lists every account", c do
      ids = Enum.map(Realtime.users(Scope.installation(c.owner)), & &1.id)
      assert c.owner.id in ids
      assert c.editor.id in ids
      assert c.outsider.id in ids
    end

    test "the single-site and no-site modes are as they were", c do
      for mode <- [:none, :single] do
        put_test_env(:tenancy_mode, mode)
        assert c.owner.id in Enum.map(Realtime.users(Scope.installation(c.editor)), & &1.id)
      end
    end
  end

  test "a real save's toast tells the lobby the actor's name and nothing else about the account", c do
    Phoenix.PubSub.subscribe(Brando.pubsub(), "presence")
    socket = admin_socket(c.editor, "lobby")

    {:ok, _, joined} =
      subscribe_and_join(socket, BrandoAdmin.LobbyChannel, "lobby", %{url: "/admin", scope_token: Realtime.token(c.scope)})

    assert_receive {BrandoAdmin.Presence, {:presence, %{user_joined: _}}}
    {:ok, _} = Brando.Content.create_identifier(Page, c.page)

    assert {:ok, _} = Brando.Pages.update_page(c.page.id, %{title: "Saved"}, c.owner)

    assert_push "toast", %{type: :mutation, payload: told}
    message = "#{c.owner.name} updated the page “Saved”"
    assert Jason.decode!(Jason.encode!(told)) == %{"name" => c.owner.name, "message" => message}

    Process.unlink(joined.channel_pid)
    close(joined)
  end

  describe "what others change" do
    setup c do
      {:ok, _} = Brando.Content.create_identifier(Page, c.page)
      :ok
    end

    test "is told in the language of the one who reads it", c do
      joined = join_lobby(c, language: :no)
      Gettext.put_locale("en")
      assert {:ok, _} = Brando.Pages.update_page(c.page.id, %{title: "Om oss"}, c.owner)
      assert_push "toast", %{payload: %{message: message}}
      assert message == "#{c.owner.name} oppdaterte side «Om oss»"
      leave_lobby(joined)
    end

    test "isn't told the one who did it, nor one who has turned it off", c do
      mine = join_lobby(c, [])
      assert {:ok, _} = Brando.Pages.update_page(c.page.id, %{title: "Mine"}, c.editor)
      refute_push "toast", _
      leave_lobby(mine)

      off = join_lobby(c, config: %Brando.Users.UserConfig{show_mutation_notifications: false})
      assert {:ok, _} = Brando.Pages.update_page(c.page.id, %{title: "Theirs"}, c.owner)
      refute_push "toast", _
      leave_lobby(off)
    end

    # A form sends its blocks and its own stamps along with every save
    test "isn't told when nothing is changed", c do
      joined = join_lobby(c, [])

      same =
        Ecto.Changeset.change(c.page,
          updated_at: NaiveDateTime.add(c.page.updated_at, 60),
          rendered_blocks: "<p>Same</p>"
        )

      assert {:ok, _} = Brando.Pages.update_page(same, c.owner)
      refute_push "toast", _
      leave_lobby(joined)
    end
  end

  defp join_lobby(c, changes) do
    Brando.Repo.update!(Ecto.Changeset.change(c.editor, changes))
    params = %{url: "/admin", scope_token: Realtime.token(c.scope)}
    {:ok, _, joined} = subscribe_and_join(admin_socket(c.editor, "lobby"), BrandoAdmin.LobbyChannel, "lobby", params)
    joined
  end

  defp leave_lobby(joined) do
    Process.unlink(joined.channel_pid)
    close(joined)
  end

  test "lobby mutation notifications strip authority metadata and drop unreadable records", c do
    Phoenix.PubSub.subscribe(Brando.pubsub(), "presence")
    socket = admin_socket(c.editor, "lobby")

    {:ok, _, joined} =
      subscribe_and_join(socket, BrandoAdmin.LobbyChannel, "lobby", %{url: "/admin", scope_token: Realtime.token(c.scope)})

    assert_receive {BrandoAdmin.Presence, {:presence, %{user_joined: _}}}

    payload = %{
      type: :mutation,
      payload: "Allowed",
      authorization: %{prefix: c.scope.prefix, schema: Page, entry_id: c.page.id}
    }

    broadcast_from!(joined, "toast", payload)
    assert_push "toast", %{type: :mutation, payload: "Allowed"} = delivered
    refute Map.has_key?(delivered, :authorization)
    broadcast_from!(joined, "toast", put_in(payload, [:authorization, :prefix], "another_site"))
    refute_push "toast", _
    Process.unlink(joined.channel_pid)
    close(joined)
    assert_receive {BrandoAdmin.Presence, {:presence, %{user_left: _}}}
  end

  defp preview_conn(user, key) do
    token = Users.generate_user_session_token(user)

    build_conn(:get, "/__livepreview?key=#{key}")
    |> init_test_session(%{user_token: token})
    |> Brando.Plug.LivePreview.call([])
  end
end
