defmodule E2EFixtureController do
  use E2eProjectWeb, :controller

  alias Brando.Content.Blocks
  alias Brando.Content.Definition.Renames
  alias Brando.Content.Definitions
  alias Brando.Drafts
  alias Brando.Images.Utils, as: ImageUtils
  alias Brando.MCP
  alias Brando.MCP.OAuth
  alias Brando.Pages
  alias Brando.Repo
  alias Brando.Revisions
  alias Brando.Users
  alias Brando.Users.TwoFactor
  alias Brando.Utils
  alias E2E.MultiSiteHosts
  alias Plug.Conn

  def login(conn, %{"email" => email}) do
    user = Users.get_user!(%{matches: %{email: email}})

    conn
    |> login_user(user)
    |> send_resp(200, "")
  end

  def setup(conn, %{"name" => scenario_name}) do
    # The browser's user agent carries the test's sandbox metadata
    case Conn.get_req_header(conn, "user-agent") do
      [beam | _] ->
        # Allow this process to use the test's transaction
        Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    end

    # The multi-site-hosts-unwritable fixture leaves the served hosts file's folder read-only
    MultiSiteHosts.restore_file_dir()

    scenario = build_scenario(scenario_name)

    # Log the user in
    conn = login_user(conn, scenario)

    send_resp(conn, 200, "")
  end

  defp build_scenario("admin-user") do
    get_admin_user()
  end

  defp build_scenario("norwegian-admin-user") do
    create_norwegian_admin_user()
  end

  defp build_scenario("lockdown-site-admin") do
    page = Repo.get_by!(Pages.Page, uri: "index", language: :en)
    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)
    create_norwegian_admin_user(:admin)
  end

  defp build_scenario("dated-meta-page") do
    create_dated_meta_page()
  end

  defp build_scenario("module-translations") do
    create_translated_pages()
  end

  defp build_scenario("translated-team") do
    user = get_admin_user()

    section =
      Brando.Content.Module
      |> Repo.get_by!(class: "team-section")
      |> Ecto.Changeset.change(code: ~s(<section b-tpl="team-section"><h2>{{ entry.title }}</h2>{{ content }}</section>))
      |> Repo.update!()

    Brando.Cache.Query.evict(section)

    member =
      Brando.Content.Module
      |> Repo.get_by!(class: "team-member")
      |> Ecto.Changeset.change(
        translations: %{
          "member" => %{
            "en" => "%{name}, %{index} of %{count}",
            "no" => "%{name}, %{index} av %{count}"
          }
        },
        code: "<h3>{{ t.member | interpolate: name: member_name, index: forloop.index, count: forloop.count }}</h3>"
      )
      |> Repo.update!()

    Brando.Cache.Query.evict(member)

    team_page!(user, section, member, {"Contributors", "contributors", "en", :draft}, [
      "Grace",
      "Alan"
    ])

    user
  end

  # A translation-only change for the Release changes table.
  defp build_scenario("module-translation-review") do
    user = create_translated_pages()
    dir = Definitions.Release.path()
    File.rm_rf!(dir)
    {:ok, _} = Definitions.export(dir, user)
    File.rm(Path.join(dir, "modules.lock.json"))
    {:ok, _} = Definitions.Release.plan(version: "2026.12.24-1")

    module = Repo.get_by!(Brando.Content.Module, class: "newsletter")
    file = release_file!(dir, module)
    File.write!(file, String.replace(File.read!(file), "Sign me up", "Subscribe"))
    user
  end

  defp build_scenario("template-video-page") do
    create_template_video_page()
  end

  defp build_scenario("captioned-video-page") do
    create_captioned_video_page()
  end

  defp build_scenario("video-covers") do
    create_video_covers_page(false)
  end

  defp build_scenario("video-explicit-poster") do
    create_video_covers_page(true)
  end

  # The E2E admin itself in Norwegian, so it still sees what it owns
  # (assistant proposals, drafts). Rolled back with the sandbox.
  defp build_scenario("admin-language-no") do
    get_admin_user()
    |> Ecto.Changeset.change(language: :no)
    |> Repo.update!()
  end

  defp build_scenario("revision-panel") do
    create_revision_panel()
  end

  # The Index page linked to a Norwegian page, which is linked to
  # another English one: the Index page's Languages drawer lists that
  # one as linked through Norwegian
  defp build_scenario("language-set") do
    create_language_set()
  end

  # A page with three rich-text variables (rich-text-rows.spec.js)
  defp build_scenario("rich-text-vars-page") do
    create_rich_text_vars_page()
  end

  # Utilities → Loose blocks: three block trees no entry links to
  defp build_scenario("loose-blocks") do
    create_loose_blocks()
  end

  # The dashboard after a database copied from another host started
  # here: two webhooks and a notification route paused
  # (`Brando.Crypto.Marker`)
  defp build_scenario("database-moved") do
    create_database_moved()
  end

  # A database another encryption secret wrote: a user whose
  # two-factor secret and a webhook whose secret do not decrypt
  defp build_scenario("encrypted-foreign") do
    create_encrypted_foreign()
  end

  # A run whose images are done, rendering the pages that show them;
  # then the run done, and one with a page it could not render
  defp build_scenario("image-sizes-pages") do
    create_image_sizes_pages()
  end

  defp build_scenario("image-sizes-pages-done") do
    end_image_sizes_run(0)
  end

  defp build_scenario("image-sizes-pages-failed") do
    end_image_sizes_run(1)
  end

  # An image Utilities → Image sizes recreates (the seeds have none)
  defp build_scenario("image-sizes-image") do
    create_image_sizes_image()
    get_admin_user()
  end

  # Two global sets the Globals screen shows, each with one text global.
  # Sorted by label, "Address" opens first.
  defp build_scenario("global-set") do
    user = get_admin_user()
    language = to_string(user.config.content_language)

    for {label, key, var_key, var_label, value} <- [
          {"Address", "address", "street", "Street", "Main Street 1"},
          {"Opening hours", "opening_hours", "weekdays", "Weekdays", "09–17"}
        ] do
      {:ok, _set} =
        Brando.Sites.create_global_set(
          %{
            label: label,
            key: key,
            language: language,
            vars: [
              %{key: var_key, label: var_label, type: :string, value: value, creator_id: user.id}
            ]
          },
          user
        )
    end

    user
  end

  defp build_scenario("global-controls") do
    user = get_admin_user()

    {:ok, _set} =
      Brando.Sites.create_global_set(
        %{
          label: "Banner",
          key: "banner",
          language: to_string(user.config.content_language),
          vars: [
            %{key: "link", label: "Link", type: :link, value: "/old", link_text: "Old", creator_id: user.id},
            %{key: "title", label: "Title", type: :string, value: "Original", creator_id: user.id},
            %{key: "color", label: "Color", type: :color, value: "#ff0000", creator_id: user.id},
            %{key: "start", label: "Start", type: :datetime, value: "2026-12-01T10:30:45.250", creator_id: user.id}
          ]
        },
        user
      )

    user
  end

  # A change in Global sets setup while an editor is filling in the values.
  defp build_scenario("reorder-global-controls") do
    user = get_admin_user()
    {:ok, set} = Brando.Sites.get_global_set(%{matches: %{key: "banner"}})
    vars = Map.new(Enum.with_index(set.vars), fn {var, index} -> {to_string(index), %{"id" => var.id}} end)
    params = %{"vars" => vars, "sort_var_ids" => ~w(1 0 2 3)}
    changeset = Brando.Sites.GlobalSet.changeset(set, params, user)
    {:ok, _} = Brando.Sites.update_global_set(changeset, user)
    user
  end

  defp build_scenario("media-upload") do
    create_media_upload_module()
  end

  defp build_scenario("content-transfer") do
    create_content_transfer()
  end

  defp build_scenario("content-transfer-media") do
    create_content_transfer_media()
  end

  # Images → Alt text with a suggestion for each kind of context
  defp build_scenario("alt-text-context") do
    create_alt_text_context()
  end

  defp build_scenario("gallery-repeated-image") do
    create_repeated_gallery_page()
  end

  defp build_scenario("gallery-in-container") do
    create_contained_gallery_page()
  end

  defp build_scenario("gallery-video-playback") do
    create_gallery_video_page()
  end

  defp build_scenario("gallery-preview") do
    {_filename, image} = create_directory_avatar()
    [gallery | _] = Repo.all(Brando.Galleries.Gallery)

    Repo.insert!(%Brando.Galleries.GalleryObject{
      gallery_id: gallery.id,
      image_id: image.id,
      sequence: 0
    })

    get_admin_user()
  end

  # An image whose file is in the media folder, so checks that look
  # for the media find it. Stays signed in as the Norwegian admin when
  # a spec has made one.
  defp build_scenario("image-file") do
    create_directory_avatar()

    Repo.get_by(Users.User, email: "norwegian-admin@brandocms.com") ||
      get_admin_user()
  end

  defp build_scenario("site-form") do
    create_site_form()
  end

  defp build_scenario("frontend-edit") do
    create_frontend_edit_page()
  end

  # Index, then a container with a multi module, its entry and a sibling
  # with a dormant rich-text field. Each has its own preview markers.
  defp build_scenario("linked-preview") do
    user = get_admin_user()

    container =
      Repo.insert!(%Brando.Content.Block{
        type: :container,
        uid: Utils.generate_uid(),
        source: Pages.Page.Blocks,
        creator_id: user.id
      })

    add = fn class, parent, type, sequence ->
      module = Repo.get_by!(Brando.Content.Module, class: class)

      module.id
      |> Blocks.build_module_block(user.id, parent.id, Pages.Page.Blocks, type)
      |> Ecto.Changeset.put_change(:sequence, sequence)
      |> Repo.insert!()
    end

    add.("rich-text-article", container, :module, 0)
    team = add.("team-section", container, :module, 1)
    add.("team-member", team, :module_entry, 0)
    Repo.insert!(%Pages.Page.Blocks{entry_id: 1, block_id: container.id, sequence: 1})
    user
  end

  # The linked preview's page with its container last on it, after more blocks
  # than the form loads before it opens
  defp build_scenario("long-linked-preview") do
    user = build_scenario("linked-preview")

    for sequence <- 2..22 do
      container =
        Repo.insert!(%Brando.Content.Block{
          type: :container,
          uid: Utils.generate_uid(),
          source: Pages.Page.Blocks,
          creator_id: user.id
        })

      Repo.insert!(%Pages.Page.Blocks{entry_id: 1, block_id: container.id, sequence: sequence})
    end

    Pages.Page.Blocks
    |> Repo.get_by!(entry_id: 1, sequence: 1)
    |> Ecto.Changeset.change(sequence: 23)
    |> Repo.update!()

    user
  end

  # Page 1 with 40 more blocks than it has, numbered in their descriptions: a
  # heading ("Heading 1"), then a text ("Text 2") and so on. The 4th is an image
  # without one, the 25th and the 38th are texts with a footnote and an anchor,
  # and the 39th is a collapsed container with a team of two and such a text.
  defp build_scenario("long-entry") do
    user = get_admin_user()
    for n <- 1..40, do: add_numbered_root(n, numbered_block(user, n))
    user
  end

  # The same with 115 more
  defp build_scenario("very-long-entry") do
    user = get_admin_user()
    for n <- 1..115, do: add_numbered_root(n, numbered_block(user, n))
    user
  end

  # Page 1 with a text whose footnote holds 40 texts, numbered likewise
  defp build_scenario("long-footnote") do
    user = get_admin_user()
    notes = for n <- 1..40, do: user |> note_text(n) |> numbered(n)
    add_numbered_root(1, noted_block(user, 100, notes))
    user
  end

  # Page 1 with a container that holds 60 headings, numbered likewise
  defp build_scenario("long-container") do
    user = get_admin_user()
    add_numbered_root(1, container_block(user, for(n <- 1..60, do: numbered(heading_block(user, n), n))))
    user
  end

  defp build_scenario("frontend-edit-planted") do
    plant_frontend_edit_lookalikes()
  end

  defp build_scenario("mcp-proposals") do
    create_mcp_proposals()
  end

  defp build_scenario("assistant-block-swap") do
    create_block_swap_proposal()
  end

  # A proposal from a connected tool creating a page whose share
  # image is a large portrait with its sizes on disk: its card shows
  # the image as its cover.
  defp build_scenario("assistant-cover") do
    create_cover_proposal()
  end

  # Connected AI tools: the guidance for building from Figma, saved
  # twice, so the editor and its history show
  defp build_scenario("mcp-figma-guidance") do
    create_figma_guidance()
  end

  # Connected AI tools → Figma connected through the site's app, with a
  # pasted token beside it: the app saved, connected, or needing a
  # reconnect. The E2E server never reaches Figma.
  defp build_scenario("mcp-figma-app") do
    create_figma_app(nil)
  end

  defp build_scenario("mcp-figma-connected") do
    create_figma_app(:connected)
  end

  defp build_scenario("mcp-figma-needs-reconnect") do
    create_figma_app(:needs_reconnect)
  end

  # The connection alone, set to apply unpublished translations
  # without review (Configuration → Integrations → Connected AI tools)
  defp build_scenario("mcp-auto-apply") do
    user = create_mcp_connection()
    [grant | _] = MCP.list_user_grants(user)
    :ok = MCP.set_auto_apply(grant.id, "unpublished_translations", user)
    user
  end

  # A proposal from a connected tool, waiting for review, that replaces
  # the file of the Index page's share image (also two projects'
  # listing image) with a copy cut wider
  defp build_scenario("mcp-image-replacement-wide") do
    create_image_replacement_proposal({2400, 1350})
  end

  defp build_scenario("assistant-applied-copy") do
    create_applied_copy_proposal()
  end

  defp build_scenario("activity-actors") do
    create_activity_actors()
  end

  # Screenshots only: a release whose definitions differ from the
  # seeded modules, planned into this node's release status. That is
  # kept per node, not per sandbox, so other tests on the server see it
  # until a fixture plans again; the suite doesn't use it.
  defp build_scenario("release-module-changes") do
    create_release_module_changes()
  end

  # Block modules → Release changes: the release updates the Example
  # module's template (the Index page uses it), changes a module edited
  # here since (a conflict), and one never applied from files
  defp build_scenario("release-review") do
    create_release_review()
  end

  # Screenshots only: a release that changes a palette's colour, adds a
  # palette and points a container at it with a new template
  defp build_scenario("release-styles") do
    create_release_styles()
  end

  # Screenshots only: a release that renames the Single Image with
  # Caption module's `show_border` var (`renamed_from`), which a block on
  # a published page (/release-rename) holds a value for, with more
  # blocks holding the old key than an apply moves, so the apply leaves
  # them for resolve --map
  defp build_scenario("release-rename-over-limit") do
    user = create_release_rename()
    module = Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
    bare_blocks!(module, "show_border", Renames.limit()[:blocks], user)
    user
  end

  # The gallery drops fit on their own. With the image rename selected,
  # they would put the apply over the block limit.
  defp build_scenario("release-rename-and-drop") do
    user = create_release_rename()
    gallery = Repo.get_by!(Brando.Content.Module, class: "gallery-controls")
    bare_blocks!(gallery, "stagger", Renames.limit()[:blocks], user)

    dir = Definitions.Release.path()
    file = release_file!(dir, gallery)

    File.write!(
      file,
      String.replace(
        File.read!(file),
        ~r/\n    var "stagger", "boolean" do\n.*?\n    end\n/s,
        "\n"
      )
    )

    edit_release_template!(dir, gallery, ~s( {% if stagger %}data-stagger="true"{% endif %}), "")
    user
  end

  # Screenshots only: the rename, with the module edited here since its
  # last apply, so the rename is in a conflict
  defp build_scenario("release-rename-conflict") do
    user = create_release_rename()
    module = Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
    module |> Ecto.Changeset.change(class: "edited-here") |> Repo.update!()
    Brando.Activity.record(:updated, module, user, fields: ["class"])
    user
  end

  # Screenshots only: the same, with the block holding a value of its
  # own under the new key, so the move is refused
  defp build_scenario("release-rename-conflict-refused") do
    user = create_release_rename()
    module = Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
    module |> Ecto.Changeset.change(class: "edited-here") |> Repo.update!()
    Brando.Activity.record(:updated, module, user, fields: ["class"])
    # The block create_release_rename/0 added, the module's newest
    block =
      Brando.Content.Block
      |> Repo.all()
      |> Enum.filter(&(&1.module_id == module.id))
      |> Enum.max_by(& &1.id)

    Repo.insert!(%Brando.Content.Var{
      block_id: block.id,
      key: "framed",
      type: :boolean,
      label: %{"en" => "Framed"},
      value_boolean: true
    })

    user
  end

  # Write with AI in the text blocks of the Index page's module
  # (Example module), which a module turns on in the module editor
  defp build_scenario("write-with-ai-module") do
    user = get_admin_user()
    module = Repo.get_by!(Brando.Content.Module, class: "example")
    {:ok, _} = Brando.Content.update_module(module, %{write_with_ai: true}, user)
    user
  end

  defp build_scenario("markdown-source") do
    E2E.MarkdownProvider.setup(get_admin_user())
  end

  defp build_scenario("video-library-folders") do
    create_video_library_folders()
  end

  # Two sites with hosts in every served-hosts state, on a server
  # started with BRANDO_E2E_MULTI_SITE=1 (MultiSiteHosts)
  defp build_scenario("multi-site-hosts") do
    MultiSiteHosts.setup(get_admin_user())
  end

  defp build_scenario("multi-site-hosts-site-admin") do
    MultiSiteHosts.setup(get_admin_user(), site_admin: true)
  end

  defp build_scenario("multi-site-hosts-unwritable") do
    MultiSiteHosts.setup(get_admin_user(), unwritable: true)
  end

  defp build_scenario("multi-site-review") do
    MultiSiteHosts.setup(get_admin_user(), review: true)
  end

  defp build_scenario("multi-site-visual") do
    MultiSiteHosts.setup(get_admin_user(), published: true, publish: :visual)
  end

  defp build_scenario("multi-site-impact") do
    MultiSiteHosts.setup(get_admin_user(), published: true, publish: :impact)
  end

  defp build_scenario("multi-site-static") do
    MultiSiteHosts.setup(get_admin_user(), static: true)
  end

  defp build_scenario("multi-site-rsync") do
    MultiSiteHosts.setup(get_admin_user(), rsync: true)
  end

  defp build_scenario("multi-site-rsync-review") do
    MultiSiteHosts.setup(get_admin_user(), rsync: :review)
  end

  defp build_scenario("multi-site-rsync-unknown") do
    MultiSiteHosts.setup(get_admin_user(), rsync: :unknown)
  end

  defp build_scenario("multi-site-rsync-choice") do
    MultiSiteHosts.setup(get_admin_user(), rsync: :choice)
  end

  defp build_scenario("multi-site-rsync-site-admin") do
    MultiSiteHosts.setup(get_admin_user(), rsync: true, site_admin: true)
  end

  defp build_scenario("multi-site-rsync-publisher") do
    MultiSiteHosts.setup(get_admin_user(), rsync: :unknown, publisher: true)
  end

  defp build_scenario("multi-site-deploy-targets") do
    MultiSiteHosts.setup(get_admin_user(), deploy_targets: true)
  end

  defp build_scenario("multi-site-static-builds") do
    MultiSiteHosts.setup(get_admin_user(), static: true, every_state: true)
  end

  defp build_scenario("multi-site-static-published") do
    MultiSiteHosts.setup(get_admin_user(), published: true)
  end

  defp build_scenario("multi-site-publish-" <> state)
       when state in ~w(changes ready failed publishing) do
    MultiSiteHosts.setup(get_admin_user(),
      published: true,
      publish: String.to_existing_atom(state)
    )
  end

  defp build_scenario("multi-site-static-no-preview-host") do
    MultiSiteHosts.setup(get_admin_user(), published: true, no_preview_host: true)
  end

  defp build_scenario("multi-site-queued") do
    MultiSiteHosts.setup(get_admin_user(), queued: true)
  end

  defp build_scenario("multi-site-many") do
    MultiSiteHosts.setup(get_admin_user(), many_sites: true)
  end

  defp build_scenario("multi-site-usage") do
    MultiSiteHosts.setup(get_admin_user(), usage: true)
  end

  # An installation upgraded before the usage table's migration ran;
  # the sandbox rolls the drop back
  defp build_scenario("multi-site-usage-no-table") do
    scenario = MultiSiteHosts.setup(get_admin_user())
    E2eProject.Repo.query!("DROP TABLE public.sites_usage_days")
    scenario
  end

  defp build_scenario(name), do: raise(CaseClauseError, term: name)

  defp numbered_block(user, n) when n in [25, 38], do: noted_block(user, n)

  defp numbered_block(user, 39) do
    members =
      for name <- ["John Doe", "Jane Doe"] do
        user
        |> module_block("Team Member", vars: %{"member_name" => name})
        |> Ecto.Changeset.put_change(:type, :module_entry)
      end

    team = module_block(user, "Team Section", [])

    user
    |> container_block([Ecto.Changeset.put_assoc(team, :children, members), noted_block(user, 39)])
    |> Ecto.Changeset.put_change(:collapsed, true)
  end

  defp numbered_block(user, 4), do: module_block(user, "Single Image with Caption", [])
  defp numbered_block(user, n) when rem(n, 2) == 1, do: heading_block(user, n)
  defp numbered_block(user, n), do: module_block(user, "Rich Text Article", refs: %{"content" => "<p>Text #{n}</p>"})
  defp heading_block(user, n), do: module_block(user, "Styled Header", refs: %{"h1" => "Heading #{n}"})

  defp note_text(user, n), do: module_block(user, "Note text", refs: %{"text" => "<p>Note #{n}</p>"})

  defp noted_block(user, n), do: noted_block(user, n, [note_text(user, n)])

  defp noted_block(user, n, notes) do
    note = Utils.generate_uid()

    slot =
      :footnote
      |> Brando.Content.BlockSlots.build("text", "Footnotes", Pages.Page.Blocks, user.id, note)
      |> Ecto.Changeset.put_assoc(:children, notes)

    marker = ~s(<sup data-footnote-uid="#{note}">•</sup> <span data-type="jump-anchor" id="here-#{n}">here</span>)

    user
    |> module_block("Article with notes", refs: %{"text" => "<p>Text #{n}#{marker}</p>"})
    |> Ecto.Changeset.put_assoc(:children, [slot])
  end

  defp module_block(user, name, content) do
    import Ecto.Query, only: [from: 2]

    from(m in Brando.Content.Module, where: fragment("?->>'en' = ?", m.name, ^name))
    |> Repo.one!()
    |> Brando.Content.Seed.block(user, content)
    |> Ecto.Changeset.change(source: Pages.Page.Blocks)
  end

  defp container_block(user, children) do
    %Brando.Content.Block{children: []}
    |> Ecto.Changeset.change(
      type: :container,
      uid: Utils.generate_uid(),
      source: Pages.Page.Blocks,
      creator_id: user.id
    )
    |> Ecto.Changeset.put_assoc(:children, children)
  end

  defp numbered(block, n), do: Ecto.Changeset.change(block, description: "Nr. #{n}", sequence: n)

  defp add_numbered_root(n, block) do
    block = block |> numbered(n) |> Repo.insert!()
    Repo.insert!(%Pages.Page.Blocks{entry_id: 1, block_id: block.id, sequence: n})
  end

  # Three seeded modules: one the release changes, one changed here since the
  # release's version was applied, one changed on both sides
  defp create_release_module_changes do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    dir = Path.join(System.tmp_dir!(), "brando-e2e-release-#{System.unique_integer([:positive])}")
    {:ok, _} = Definitions.export(dir, user)
    opts = [path: dir, version: "2026.11.17-1"]
    # Records every module as applied: the database equals the files
    {:ok, _} = Definitions.Release.plan(opts)

    [release, admin, both] =
      from(m in Brando.Content.Module,
        where: is_nil(m.parent_id) and is_nil(m.deleted_at) and is_nil(m.source_module_id),
        order_by: [asc: m.sequence, asc: m.id],
        limit: 3
      )
      |> Repo.all()

    edit_release_class!(dir, release)

    for module <- [admin, both],
        do: module |> Ecto.Changeset.change(class: "edited-here") |> Repo.update!()

    edit_release_class!(dir, both)

    # :unchanged when an earlier shot planned the same state
    status = Definitions.ReleaseStatus.refresh(nil, opts)
    true = status in [:planned, :unchanged]
    File.rm_rf!(dir)
    user
  end

  defp create_release_review do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    dir = Definitions.Release.path()
    File.rm_rf!(dir)
    {:ok, _} = Definitions.export(dir, user)
    File.rm(Path.join(dir, "modules.lock.json"))
    {:ok, _} = Definitions.Release.plan(version: "2026.11.16-1")

    example = Repo.get_by!(Brando.Content.Module, class: "example")

    edit_release_template!(
      dir,
      example,
      ~s(<article b-tpl="example">),
      ~s(<article b-tpl="example" class="from-the-release">)
    )

    [conflict, never] =
      from(m in Brando.Content.Module,
        where:
          is_nil(m.parent_id) and is_nil(m.deleted_at) and is_nil(m.source_module_id) and
            m.id != ^example.id,
        order_by: [asc: m.sequence, asc: m.id],
        limit: 2
      )
      |> Repo.all()

    conflict |> Ecto.Changeset.change(class: "edited-here") |> Repo.update!()
    Brando.Activity.record(:updated, conflict, user, fields: ["class"])
    edit_release_class!(dir, conflict)

    never |> Ecto.Changeset.change(class: "made-here") |> Repo.update!()
    Repo.delete_all(from(a in Brando.Content.DefinitionApply, where: a.uid == ^never.uid))
    user
  end

  # `count` blocks of `module` in no entry, each holding the boolean `key`
  defp bare_blocks!(module, key, count, user) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    blocks =
      for _ <- 1..count,
          do: %{
            uid: Utils.generate_uid(),
            type: :module,
            module_id: module.id,
            module_origin: :local,
            creator_id: user.id,
            inserted_at: now,
            updated_at: now
          }

    {_, inserted} = Repo.insert_all(Brando.Content.Block, blocks, returning: [:id])

    Repo.insert_all(
      Brando.Content.Var,
      for(
        %{id: id} <- inserted,
        do: %{
          block_id: id,
          key: key,
          type: :boolean,
          label: %{"en" => key},
          inserted_at: now,
          updated_at: now
        }
      )
    )
  end

  defp create_release_rename do
    user = get_admin_user()
    dir = Definitions.Release.path()
    File.rm_rf!(dir)
    {:ok, _} = Definitions.export(dir, user)
    File.rm(Path.join(dir, "modules.lock.json"))
    {:ok, _} = Definitions.Release.plan(version: "2026.11.22-1")

    module = Repo.get_by!(Brando.Content.Module, class: "single-image-caption")

    block =
      Repo.insert!(%Brando.Content.Block{
        uid: Utils.generate_uid(),
        type: :module,
        module_id: module.id,
        creator_id: user.id
      })

    Repo.insert!(%Brando.Content.Var{
      block_id: block.id,
      key: "show_border",
      type: :boolean,
      label: %{"en" => "Show border"},
      value_boolean: true
    })

    file = release_file!(dir, module)
    source = File.read!(file)

    edited =
      String.replace(
        source,
        ~s(var "show_border", "boolean" do\n),
        ~s(var "framed", "boolean" do\n      renamed_from "show_border"\n)
      )

    File.write!(file, edited)
    publish_renamed_block!(dir, module, block, user)
    user
  end

  # The block on a published page (/release-rename), and the release's
  # template reading the new key under its own attribute: the page shows
  # `data-framed` only once the apply has moved the value and rendered it
  defp publish_renamed_block!(dir, module, block, user) do
    edit_release_template!(
      dir,
      module,
      ~s({% if show_border %}data-border="true"{% endif %}),
      ~s({% if framed %}data-framed="true"{% endif %})
    )

    publish_block!(module, block, user, "Release rename", "release-rename")
  end

  # The block alone on a published page at `uri`, rendered
  defp publish_block!(module, block, user, title, uri, language \\ :en) do
    import Ecto.Query, only: [from: 2]

    Repo.update_all(
      from(b in Brando.Content.Block, where: b.id == ^block.id),
      set: [source: Pages.Page.Blocks]
    )

    Blocks.sync_blocks([block.id], module.id)

    page =
      Repo.insert!(%Pages.Page{
        title: title,
        uri: uri,
        language: language,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)
  end

  defp create_release_styles do
    user = get_admin_user()
    dir = Definitions.Release.path()
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    palette = fn uid, name, key, background ->
      """
      defmodule E2E.Palettes.#{name} do
        use Brando.Content.Definition
        kind :palette
        uid "#{uid}"
        name "#{name}"
        namespace "site"
        key "#{key}"

        colors do
          color :background, "#{background}" do
            name "Background"
          end

          color :foreground, "#000000" do
            name "Text"
          end
        end
      end
      """
    end

    container = fn palette_uid, code ->
      """
      defmodule E2E.Containers.Tinted do
        use Brando.Content.Definition
        kind :container
        uid "e2e-container-tinted"
        name "Tinted section"
        namespace "Sections"
        palette "#{palette_uid}"
        template :liquid, ~S(#{code})
      end
      """
    end

    File.write!(
      Path.join(dir, "paper.exs"),
      palette.("e2e-palette-paper", "Paper", "paper", "#fff9f4")
    )

    File.write!(
      Path.join(dir, "tinted.exs"),
      container.("e2e-palette-paper", ~s(<section b-section="site-paper">{{ content }}</section>))
    )

    {:ok, bundle} = Definitions.read(dir)
    {:ok, plan} = Definitions.plan(bundle, user)
    {:ok, _} = Definitions.apply(plan, user)
    {:ok, _} = Definitions.Release.plan(version: "2026.11.23-1")

    File.write!(
      Path.join(dir, "paper.exs"),
      palette.("e2e-palette-paper", "Paper", "paper", "#f0ebe4")
    )

    File.write!(
      Path.join(dir, "night.exs"),
      palette.("e2e-palette-night", "Night", "night", "#101820")
    )

    File.write!(
      Path.join(dir, "tinted.exs"),
      container.("e2e-palette-night", ~s(<aside b-section="site-night">{{ content }}</aside>))
    )

    user
  end

  defp release_file!(dir, module) do
    [file] =
      dir
      |> Path.join("**/*.exs")
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ ~s(uid "#{module.uid}")))

    file
  end

  defp edit_release_template!(dir, module, from, to) do
    [file] =
      dir
      |> Path.join("**/*.exs")
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ ~s(uid "#{module.uid}")))

    [_, template] = Regex.run(~r/template_file :\w+, "([^"]+)"/, File.read!(file))
    path = Path.join(Path.dirname(file), template)
    File.write!(path, String.replace(File.read!(path), from, to))
  end

  defp edit_release_class!(dir, module) do
    [file] =
      dir
      |> Path.join("**/*.exs")
      |> Path.wildcard()
      |> Enum.filter(&(File.read!(&1) =~ ~s(uid "#{module.uid}")))

    source = File.read!(file)

    File.write!(
      file,
      String.replace(source, ~r/^  class .*$/m, ~s(  class "from-the-release"), global: false)
    )
  end

  # Videos added without a field of their own (`config_target: "default"`),
  # two of them filed in the library's `default` folder: what a field with its
  # own video cfg finds under the picker's "Whole library".
  defp create_video_library_folders do
    user = get_admin_user()
    folder_id = BrandoAdmin.Images.FolderBrowser.folder_id_for("default", "videos")

    for {title, remote_id, folder_id} <- [
          {"Harbour at dawn", "harbour01", folder_id},
          {"Studio tour", "studio01", folder_id},
          {"Workshop", "workshop01", nil}
        ] do
      Repo.insert!(%Brando.Videos.Video{
        type: :youtube,
        title: title,
        remote_id: remote_id,
        source_url: "https://www.youtube.com/watch?v=#{remote_id}",
        width: 1920,
        height: 1080,
        config_target: "default",
        folder_id: folder_id,
        creator_id: user.id
      })
    end

    user
  end

  # A published page (`/dated-projects`) whose Liquid module lists the projects
  # chosen from the `dated` datasource, with each one's start time as stored
  # and through the `date` filter. Alpha is chosen, and its start time holds a
  # date alone, as the date picker wrote it before the field had the date and
  # time picker.
  defp create_dated_meta_page do
    user = get_admin_user()
    alpha = E2eProject.Repo.get_by!(E2eProject.Projects.Project, slug: "test-project-alpha")

    identifier =
      Repo.get_by!(Brando.Content.Identifier,
        schema: E2eProject.Projects.Project,
        entry_id: alpha.id
      )

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Utils.generate_uid(),
        type: :liquid,
        name: %{"en" => "Dated projects", "no" => "Daterte prosjekter"},
        namespace: %{"en" => "03 DATASOURCE", "no" => "03 DATAKILDE"},
        class: "dated-projects",
        code: """
        {% for item in entries_with_meta %}<p class="starts">{{ item.meta.starts_at }}</p>\
        <p class="starts-formatted">{{ item.meta.starts_at | date: "%d.%m.%Y %H:%M" }}</p>{% endfor %}
        """,
        datasource: true,
        datasource_module: "Elixir.E2eProject.Projects.Project",
        datasource_type: :selection,
        datasource_query: "dated"
      })

    page =
      Repo.insert!(%Pages.Page{
        title: "Dated projects",
        uri: "dated-projects",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    params = %{
      "uid" => Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Pages.Page.Blocks),
      "block_identifiers" => [%{"identifier_id" => identifier.id, "sequence" => 0}],
      "identifier_metas" => %{
        "#{inspect(E2eProject.Projects.Project)}_#{alpha.id}" => %{
          "day" => nil,
          "starts_at" => "2026-12-01"
        }
      }
    }

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Repo.insert!()

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    Blocks.render_entry(Pages.Page, page.id)
    user
  end

  # A published contact form on a published page, in a module's form var. The
  # page is rendered as a save would, so it serves stored block HTML.
  defp create_site_form do
    user = get_admin_user()

    {:ok, form} =
      Brando.Forms.create_form(
        %{
          "title" => "Contact us",
          "key" => "contact",
          "language" => "en",
          "status" => "published",
          "success_message" => "Thanks, we will be in touch.",
          "fields" => [
            %{
              "key" => "name",
              "type" => "text",
              "label" => "Name",
              "required" => "true",
              "width" => "half"
            },
            %{
              "key" => "email",
              "type" => "email",
              "label" => "Email",
              "required" => "true",
              "width" => "half"
            },
            %{"key" => "message", "type" => "textarea", "label" => "Message"}
          ]
        },
        user
      )

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Contact form"},
        class: "contact-form",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: "{% form contact %}",
        refs: [],
        vars: [
          %Brando.Content.Var{
            key: "contact",
            label: %{"en" => "Form"},
            type: :form,
            form_id: form.id
          }
        ]
      })

    page =
      Repo.insert!(%Pages.Page{
        title: "Contact",
        uri: "contact-us",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    params = %{
      "uid" => Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Pages.Page.Blocks),
      "vars" => [
        %{
          "key" => "contact",
          "label" => %{"en" => "Form"},
          "type" => "form",
          "form_id" => form.id
        }
      ]
    }

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Repo.insert!()

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    Blocks.render_entry(Pages.Page, page.id)
    user
  end

  defp create_translated_pages do
    user = get_admin_user()

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Newsletter", "no" => "Nyhetsbrev"},
        class: "newsletter",
        namespace: %{"en" => "Content"},
        help_text: %{},
        translations: %{
          "invite" => %{"en" => "Subscribe to %{title}", "no" => "Abonner på %{title}"},
          "email" => %{"en" => "Your email", "no" => "Din e-post"},
          "Sign_Up" => %{"en" => "Sign me up", "no" => "Meld meg på"}
        },
        code: """
        <section class="newsletter">
          <h2>{{ t['invite'] | interpolate: title: entry['title'] }}</h2>
          <input type="email" placeholder="{{ t['email'] }}" aria-label="{{ t.email }}">
          <button type="button">{{ t.Sign_Up }}</button>
        </section>
        """
      })

    Brando.Cache.Query.evict_schema(Brando.Content.Module)

    for {language, uri} <- [en: "newsletter", no: "nyhetsbrev"] do
      block =
        Repo.insert!(%Brando.Content.Block{
          type: :module,
          module_id: module.id,
          uid: Utils.generate_uid(),
          creator_id: user.id
        })

      publish_block!(module, block, user, "Field Notes", uri, language)
    end

    user
  end

  # A published page (`/template-video`) whose module renders a video file
  # with `{% video %}` and no options, rendered as a save would
  defp create_template_video_page do
    user = get_admin_user()
    file = "videos/e2e-template-video.mp4"
    path = Path.join(Brando.config(:media_path), file)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.expand("../../playwright/fixtures/video.mp4", __DIR__), path)

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Template video", "no" => "Malvideo"},
        class: "template-video",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: ~s(<div class="template-video">{% video "#{Utils.media_url(file)}" %}</div>)
      })

    block =
      Repo.insert!(%Brando.Content.Block{
        type: :module,
        module_id: module.id,
        uid: Utils.generate_uid(),
        creator_id: user.id
      })

    publish_block!(module, block, user, "Template video", "template-video")
    user
  end

  # The same Bunny video with a shared library thumbnail and a cover
  # chosen for this block alone. Both images are local to the fixture.
  defp create_video_covers_page(explicit_poster?) do
    user = get_admin_user()
    module = Repo.get_by!(Brando.Content.Module, class: "video-player")
    shared = create_labelled_image("shared-cover", {900, 900}, "Location", [35, 84, 70])
    cover = create_labelled_image("block-cover", {900, 900}, "Studio", [38, 63, 92])

    if explicit_poster? do
      ref = Repo.get_by!(Brando.Content.Ref, module_id: module.id, name: "video")
      updated = put_in(ref.data.data.poster, "/media/" <> shared.path)
      Repo.update!(Ecto.Changeset.change(ref, data: updated.data))
    end

    video =
      Repo.insert!(%Brando.Videos.Video{
        type: :bunny,
        title: "An interview with the director",
        meta: %{"bunny" => %{"video_guid" => Ecto.UUID.generate()}},
        thumbnail_id: shared.id,
        config_target: "default",
        width: 1280,
        height: 720,
        creator_id: user.id
      })

    block =
      Repo.insert!(%Brando.Content.Block{
        type: :module,
        module_id: module.id,
        uid: Utils.generate_uid(),
        creator_id: user.id,
        refs: [
          %Brando.Content.Ref{
            name: "video",
            uid: Utils.generate_uid(),
            video_id: video.id,
            data: %Brando.Villain.Blocks.VideoBlock{
              type: "video",
              data: %Brando.Villain.Blocks.VideoBlock.Data{cover_image_id: cover.id}
            }
          }
        ]
      })

    publish_block!(module, block, user, "Director interview", "director-interview")
    user
  end

  # A published page (`/captioned-video`) whose block shows a video file
  # through a video ref, with a cover, a play button and a caption
  defp create_captioned_video_page do
    user = get_admin_user()
    file = "videos/e2e-captioned-video.mp4"
    path = Path.join(Brando.config(:media_path), file)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.expand("../../playwright/fixtures/video.mp4", __DIR__), path)

    video =
      Repo.insert!(%Brando.Videos.Video{
        type: :external_file,
        source_url: Utils.media_url(file),
        width: 1920,
        height: 1080,
        creator_id: user.id
      })

    {:ok, module} =
      Brando.Content.create_module(
        %{
          name: %{"en" => "Captioned video", "no" => "Video med bildetekst"},
          namespace: %{"en" => "Content"},
          help_text: %{},
          class: "captioned-video",
          code: ~s(<div class="captioned-video">{% ref refs.clip %}</div>),
          refs: [
            %{name: "clip", uid: Utils.generate_uid(), data: %{type: "video", data: %{}}}
          ]
        },
        user
      )

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Pages.Page.Blocks),
          "refs" => [
            %{
              "uid" => Utils.generate_uid(),
              "name" => "clip",
              "video_id" => video.id,
              "data" => %{
                "type" => "video",
                "data" => %{
                  "play_button" => true,
                  "cover" => "svg",
                  "title" => "<p>A caption</p>"
                }
              }
            }
          ]
        },
        user
      )
      |> Repo.insert!()

    page =
      Repo.insert!(%Pages.Page{
        title: "Captioned video",
        uri: "captioned-video",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)
    user
  end

  # A published page for frontend edit mode (`/frontend-edit`): a headline
  # block, a container holding a text block, and an embedded shared fragment.
  # Rendered as a save would, so the page serves stored block HTML.
  defp create_frontend_edit_page do
    import Ecto.Query, only: [from: 2]
    user = get_admin_user()

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Headline", "no" => "Overskrift"},
        class: "frontend-edit-headline",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: ~s(<div class="fe-block"><h2 class="fe-headline">{{ headline }}</h2>{% ref refs.body %}</div>),
        refs: [
          %Brando.Content.Ref{
            name: "body",
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.TextBlock{
              type: "text",
              data: %Brando.Villain.Blocks.TextBlock.Data{text: ""}
            }
          }
        ],
        vars: [
          %Brando.Content.Var{
            key: "headline",
            label: %{"en" => "Headline", "no" => "Overskrift"},
            type: :string
          }
        ]
      })

    # Inserted past the context, so drop the module list an earlier test cached.
    Brando.Cache.Query.evict_schema(Brando.Content.Module)

    block = fn source, headline, parent ->
      params = %{
        "uid" => Utils.generate_uid(),
        "type" => "module",
        "module_id" => module.id,
        "creator_id" => user.id,
        "parent_id" => parent && parent.id,
        "source" => to_string(source),
        "vars" => [
          %{
            "key" => "headline",
            "label" => %{"en" => "Headline", "no" => "Overskrift"},
            "type" => "string",
            "value" => headline
          }
        ],
        "refs" => [
          %{
            "uid" => Utils.generate_uid(),
            "name" => "body",
            "data" => %{"type" => "text", "data" => %{"text" => "<p>Body of #{headline}</p>"}}
          }
        ]
      }

      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Repo.insert!()
    end

    insert_block = fn params ->
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        Map.merge(%{"uid" => Utils.generate_uid(), "creator_id" => user.id}, params),
        user
      )
      |> Repo.insert!()
    end

    fragment =
      Repo.insert!(%Pages.Fragment{
        title: "Shared notice",
        parent_key: "frontend-edit",
        key: "notice",
        language: :en,
        status: :published,
        creator_id: user.id
      })

    fragment_text = block.(Pages.Fragment.Blocks, "Shared notice text", nil)

    Repo.insert!(
      struct(Pages.Fragment.Blocks, %{
        entry_id: fragment.id,
        block_id: fragment_text.id,
        sequence: 0
      })
    )

    {:ok, _} = Blocks.render_entry(Pages.Fragment, fragment.id)

    page =
      Repo.insert!(%Pages.Page{
        title: "Frontend edit",
        uri: "frontend-edit",
        language: :en,
        status: :published,
        template: "frontend_edit.html",
        creator_id: user.id
      })

    source = Pages.Page.Blocks
    intro = block.(source, "Welcome to the page", nil)
    container = insert_block.(%{"type" => "container", "source" => to_string(source)})
    _child = block.(source, "Inside the section", container)

    embed =
      insert_block.(%{
        "type" => "fragment",
        "fragment_id" => fragment.id,
        "source" => to_string(source)
      })

    # A block printing the page's title with the Liquid tag.
    title_module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Page title", "no" => "Sidetittel"},
        class: "frontend-edit-title",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: ~s(<p class="fe-block-title">On {% editable_field entry.title %}</p>),
        refs: [],
        vars: []
      })

    title_block =
      insert_block.(%{
        "type" => "module",
        "module_id" => title_module.id,
        "source" => to_string(source)
      })

    # A listing of selected projects: a datasource block with Alpha selected.
    featured_module = Repo.get_by!(Brando.Content.Module, class: "featured-projects")

    featured =
      insert_block.(%{
        "type" => "module",
        "module_id" => featured_module.id,
        "source" => to_string(source)
      })

    alpha = Repo.get_by!(E2eProject.Projects.Project, slug: "test-project-alpha")

    alpha_identifier =
      Repo.one!(
        from i in Brando.Content.Identifier,
          where: i.entry_id == ^alpha.id and i.schema == ^to_string(E2eProject.Projects.Project)
      )

    Repo.insert!(%Brando.Content.BlockIdentifier{
      block_id: featured.id,
      identifier_id: alpha_identifier.id,
      sequence: 0
    })

    # A picture block without an image yet, from the seeded live preview module.
    picture_module =
      Repo.get_by!(Brando.Content.Module,
        name: %{"en" => "Single Image with Caption", "no" => "Enkelt bilde med bildetekst"}
      )

    picture =
      picture_module.id
      |> Blocks.build_module_block(user.id, nil, source, :module)
      |> Repo.insert!()
      |> Repo.preload(:vars)

    for %{key: "caption"} = var <- picture.vars do
      var |> Ecto.Changeset.change(value: "A picture caption") |> Repo.update!()
    end

    [intro, container, embed, picture, title_block, featured]
    |> Enum.with_index()
    |> Enum.each(fn {root, sequence} ->
      Repo.insert!(struct(source, %{entry_id: page.id, block_id: root.id, sequence: sequence}))
    end)

    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)

    # A project whose template marks its title, introduction and listing
    # image as editable fields (`project_html/detail.html.heex`).
    {_filename, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(focal: %Brando.Images.Focal{x: 50, y: 50})
      |> Repo.update!()

    client =
      Repo.insert!(%E2eProject.Projects.Client{name: "Alpha client", slug: "alpha-client"})

    E2eProject.Projects.Project
    |> Repo.get_by!(slug: "test-project-alpha")
    |> Ecto.Changeset.change(
      introduction: "<p>An introduction to Alpha.</p>",
      listing_image_id: image.id,
      client_id: client.id
    )
    |> Repo.update!()

    user
  end

  # What someone who can only write rich text can do to the `frontend-edit`
  # page: look-alikes of the overlay's configuration in the first block's text,
  # saved through the block changeset, so the sanitizer has passed them. Their
  # manifest lists that block, and their editor address sets the page's title.
  defp plant_frontend_edit_lookalikes do
    import Ecto.Query, only: [from: 2]
    user = get_admin_user()
    page = Repo.get_by!(Pages.Page, uri: "frontend-edit")

    block =
      Repo.one!(
        from b in Brando.Content.Block,
          join: j in Pages.Page.Blocks,
          on: j.block_id == b.id,
          where: j.entry_id == ^page.id and j.sequence == 0,
          preload: [:refs, :vars, :children, :block_identifiers, :table_rows]
      )

    config =
      %{
        active: true,
        cookie: "planted",
        editorUrl: "javascript:parent.document.title='planted-config-ran';void 0//",
        text: %{},
        manifest: %{
          owners: %{"planted" => %{editable: true}},
          blocks: %{block.uid => %{owner: "planted", target: block.uid}},
          fields: %{}
        }
      }
      |> Jason.encode!()
      |> String.replace("{", "{ ")
      |> String.replace("}", " }")

    id = "brando-frontend-edit-config"

    # The second is for a lookup through `document.currentScript`, which the
    # image's name replaces, and its previous sibling's id and type.
    text =
      ~s(<p>Body of the planted block</p>) <>
        ~s(<p id="#{id}" style="display:none">#{config}</p>) <>
        ~s(<a id="#{id}" type="application/json" style="display:none">#{config}</a>) <>
        ~s(<img name="currentScript">)

    ref = hd(block.refs)

    params = %{
      "refs" => [
        %{
          "id" => ref.id,
          "uid" => ref.uid,
          "name" => ref.name,
          "data" => %{"type" => "text", "data" => %{"text" => text}}
        }
      ]
    }

    block
    |> Brando.Content.Block.recursive_block_changeset(params, user)
    |> Repo.update!()

    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)

    user
  end

  # Changes by every kind of actor, for Configuration → Activity: the admin's
  # own save, a proposal from the Assistant and one from Claude Code over MCP,
  # both approved and applied by the admin, scheduled publishing and the
  # system's trash purge.
  defp create_activity_actors do
    alias Brando.Content.Proposals
    alias Brando.Content.Proposals.Tools

    user = get_admin_user()

    page = fn title, uri ->
      {:ok, page} =
        Pages.create_page(
          %{title: title, uri: uri, language: "en", template: "default.html", status: :draft},
          user
        )

      page
    end

    apply_proposal = fn page, title, origin, client ->
      op = %{
        "op" => "set_fields",
        "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
        "fields" => %{"title" => title}
      }

      context = %Tools.Context{actor: user, origin: origin, client: client}

      {:ok, %{proposal_id: id, version: version}} =
        Tools.call(
          "prepare_proposal",
          %{"summary" => "Retitle #{page.title}", "operations" => [op]},
          context
        )

      {:ok, _} = Proposals.approve(id, version, user)
      {:ok, _} = Proposals.apply(id, version, user)
    end

    hotel = page.("Example Hotel", "activity-example-hotel")
    {:ok, _} = Pages.update_page(hotel.id, %{meta_description: "By the sea"}, user)

    apply_proposal.(
      page.("Villa Tide", "activity-villa-tide"),
      "Villa Tide, by the fjord",
      :assistant,
      nil
    )

    apply_proposal.(
      page.("Aker brygge", "activity-aker-brygge"),
      "Aker brygge, the wharf",
      :mcp,
      "Claude Code"
    )

    Brando.Activity.with_source(:scheduler, fn ->
      {:ok, _} = Pages.update_page(hotel.id, %{status: :published}, user)
    end)

    gone = page.("Old lobby", "activity-old-lobby")
    Repo.delete!(gone)
    Brando.Activity.deleted(gone, :system, false, %{"purged" => true})

    user
  end

  # Two proposals from Claude Code over MCP, prepared the way BrandoMCP
  # prepares them: `Proposals.Tools` with the user and no conversation. One is
  # applied in the test, the other rejected.
  defp create_mcp_proposals do
    user = get_admin_user()
    alias Brando.Content.Proposals.Tools

    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    for {title, uri, new_title, summary} <- [
          {"MCP review", "mcp-review", "MCP review, from Claude Code", "Retitle the MCP review page"},
          {"MCP rejected", "mcp-rejected", "Should not be applied", "Retitle the MCP rejected page"}
        ] do
      {:ok, page} =
        Pages.create_page(
          %{title: title, uri: uri, language: "en", template: "default.html", status: :draft},
          user
        )

      op = %{
        "op" => "set_fields",
        "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
        "fields" => %{"title" => new_title}
      }

      {:ok, %{applicable: true}} =
        Tools.call("prepare_proposal", %{"summary" => summary, "operations" => [op]}, context)
    end

    user
  end

  defp create_mcp_connection do
    user = get_admin_user()
    tenant = MCP.tenant(nil, nil)
    :ok = MCP.set_enabled(tenant, true, user)

    Repo.insert!(%MCP.Grant{
      user_id: user.id,
      resource: MCP.resource(tenant),
      client_id: "https://claude.ai/oauth/mcp-oauth-client-metadata",
      client_name: "Claude",
      redirect_uri: "https://claude.ai/api/mcp/auth_callback",
      scope: "content"
    })

    user
  end

  defp create_cover_proposal do
    alias Brando.Content.Proposals.Tools

    user = get_admin_user()
    image = create_sized_portrait()
    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    op = %{
      "op" => "create_entry",
      "content_type" => "Brando.Pages.Page",
      "ref" => "harbour",
      "fields" => %{
        "title" => "The harbour at dusk",
        "uri" => "harbour-at-dusk",
        "language" => "en",
        "template" => "default.html",
        "meta_image_id" => %{"kind" => "image", "id" => image.id}
      }
    }

    {:ok, %{applicable: true}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Add the harbour page", "operations" => [op]},
        context
      )

    user
  end

  defp create_image_replacement_proposal(new_dimensions) do
    alias Brando.Content.Proposals.Tools

    user = get_admin_user()
    old = create_labelled_image("harbour", {1600, 1200}, "Harbour", [32, 64, 96])

    new =
      create_labelled_image("harbour-better", new_dimensions, "Harbour, better", [96, 120, 60])

    index = Repo.get_by!(Pages.Page, uri: "index", language: "en")
    index |> Ecto.Changeset.change(meta_image_id: old.id) |> Repo.update!()

    for slug <- ["test-project-alpha", "test-project-beta"],
        project = Repo.get_by(E2eProject.Projects.Project, slug: slug),
        do: project |> Ecto.Changeset.change(listing_image_id: old.id) |> Repo.update!()

    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    op = %{
      "op" => "replace_image_file",
      "asset" => %{"kind" => "image", "id" => old.id},
      "with" => %{"kind" => "image", "id" => new.id}
    }

    {:ok, %{applicable: true}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Use the better harbour photo", "operations" => [op]},
        context
      )

    user
  end

  # A landscape of `{width, height}` with `label` on it, saved with its
  # small size and square thumb as image processing would, with its hash.
  defp create_labelled_image(name, {width, height}, label, color) do
    name = "e2e-#{name}-#{System.unique_integer([:positive])}"
    {:ok, base} = Image.new(width, height, color: color)
    {:ok, text} = Image.Text.text(label, font_size: div(height, 8), text_fill_color: :white)
    {:ok, original} = Image.compose(base, text, x: :center, y: :middle)

    write = fn image, folder ->
      relative = Path.join(["images", "site", "default", folder, name <> ".jpg"])
      path = Path.join(Brando.config(:media_path), relative)
      File.mkdir_p!(Path.dirname(path))
      Image.write!(image, path, quality: 82)
      relative
    end

    {:ok, small} = Image.resize(original, 700 / width)
    {:ok, thumb} = Image.thumbnail(original, 400, crop: :center)
    path = write.(original, "original")
    file = Path.join(Brando.config(:media_path), path)

    Repo.insert!(%Brando.Images.Image{
      path: path,
      status: :processed,
      width: width,
      height: height,
      config_target: "default",
      formats: [:jpg],
      content_hash: :sha256 |> :crypto.hash(File.read!(file)) |> Base.encode16(case: :lower),
      focal: %Brando.Images.Focal{x: 50, y: 50},
      sizes: %{"small" => write.(small, "small"), "thumb" => write.(thumb, "thumb")}
    })
  end

  # A 1875x2500 portrait with fine detail, saved in the E2E app's sizes as
  # image processing would: the square thumb and small.
  defp create_sized_portrait do
    name = "e2e-portrait-#{System.unique_integer([:positive])}"
    {width, height} = {1875, 2500}

    stripes =
      for i <- 0..124 do
        {:ok, band} =
          Image.new(width, 20, color: if(rem(i, 2) == 0, do: [32, 64, 96], else: [224, 176, 96]))

        band
      end

    {:ok, base} = Image.join(stripes, across: 1)
    {:ok, label} = Image.Text.text("Harbour 1875 × 2500", font_size: 160, text_fill_color: :white)
    {:ok, original} = Image.compose(base, label, x: :center, y: :middle)

    write = fn image, folder ->
      relative = Path.join(["images", "site", "default", folder, name <> ".jpg"])
      path = Path.join(Brando.config(:media_path), relative)
      File.mkdir_p!(Path.dirname(path))
      Image.write!(image, path, quality: 82)
      relative
    end

    {:ok, small} = Image.resize(original, 700 / width)
    {:ok, thumb} = Image.thumbnail(original, 400, crop: :center)

    Repo.insert!(%Brando.Images.Image{
      path: write.(original, "original"),
      status: :processed,
      width: width,
      height: height,
      config_target: "default",
      formats: [:jpg],
      focal: %Brando.Images.Focal{x: 50, y: 40},
      sizes: %{"small" => write.(small, "small"), "thumb" => write.(thumb, "thumb")}
    })
  end

  # A proposal from a connected tool, waiting for review, that replaces the
  # Index page's first block with a new Example module block: one insert and
  # one deletion.
  defp create_block_swap_proposal do
    alias Brando.Content.Proposals.Tools

    user = get_admin_user()
    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}
    module = Repo.get_by!(Brando.Content.Module, class: "example")
    index = Repo.get_by!(Pages.Page, uri: "index", language: "en")

    [%{block: %{uid: old}} | _] =
      Brando.Content.Transfer.Catalog.load!(Pages.Page, index.id, user).entry_blocks

    target = %{"content_type" => "Brando.Pages.Page", "id" => index.id}

    ops = [
      %{
        "op" => "insert_block",
        "target" => target,
        "module" => "local:#{module.id}",
        "placement" => %{"after" => old},
        "uid" => "swap",
        "texts" => %{
          "h1" => "Why work with us?",
          "p" => "We work with students, designers, companies and schools that want to shape design practice."
        }
      },
      %{"op" => "delete_block", "target" => target, "block_uid" => old}
    ]

    {:ok, %{applicable: true}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Swap the first block", "operations" => ops},
        context
      )

    user
  end

  # A proposal from a connected tool that copies "Project video VG" from the
  # Identity page to the top of the team on Strategy (published), Strategi
  # (published, Norwegian) and Branding (draft).
  defp create_applied_copy_proposal do
    import Ecto.Query, only: [from: 2]
    alias Brando.Content.Proposals.Tools

    user = get_admin_user()

    section =
      Repo.one!(from(m in Brando.Content.Module, where: m.class == "team-section", limit: 1))

    member =
      Repo.one!(from(m in Brando.Content.Module, where: m.parent_id == ^section.id, limit: 1))

    {identity, [video | _]} =
      team_page!(
        user,
        section,
        member,
        {"Identity", "projects/category/identity", "en", :published},
        [
          "Project video VG",
          "Aker"
        ]
      )

    targets =
      for {page, members} <- [
            {{"Strategy", "projects/category/strategy-and-positioning-for-growing-companies", "en", :published},
             ["Example Hotel", "Aker"]},
            {{"Strategi", "prosjekter/kategori/strategi", "no", :published}, ["Example Hotel", "Aker"]},
            {{"Branding", "projects/category/branding", "en", :draft}, ["Example Hotel"]}
          ] do
        team_page!(user, section, member, page, members)
      end

    ops =
      for {page, [first | _]} <- targets do
        %{
          "op" => "copy_block",
          "target" => %{"content_type" => "Brando.Pages.Page", "id" => identity.id},
          "block_uid" => video,
          "to" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
          "placement" => %{"before" => first}
        }
      end

    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}
    summary = "Put the project video for VG first in the selected projects"

    {:ok, %{applicable: true}} =
      Tools.call("prepare_proposal", %{"summary" => summary, "operations" => ops}, context)

    user
  end

  defp team_page!(user, section, member, {title, uri, language, status}, members) do
    {:ok, page} =
      Pages.create_page(
        %{title: title, uri: uri, language: language, template: "default.html", status: status},
        user
      )

    team =
      team_block!(user, section, nil, 0, [
        %{
          "type" => "string",
          "key" => "section_title",
          "label" => "Section title",
          "value" => "Selected projects"
        }
      ])

    uids =
      for {name, n} <- Enum.with_index(members) do
        team_block!(user, member, team.id, n, [
          %{
            "type" => "string",
            "key" => "member_name",
            "label" => "Name",
            "value" => name,
            "sequence" => 0
          },
          %{
            "type" => "string",
            "key" => "member_role",
            "label" => "Role",
            "value" => "Case",
            "sequence" => 1
          }
        ]).uid
      end

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: team.id, sequence: 0}))

    # The revision an undo goes back to holds the blocks too.
    {:ok, _} =
      Revisions.create_revision(
        Brando.Content.Transfer.Catalog.load!(Pages.Page, page.id, user),
        user
      )

    {page, uids}
  end

  # An image with its original and no sizes yet: recreating it makes them
  # (the directory avatar's sizes are its original, which a recreate deletes)
  defp create_image_sizes_image do
    relative_path = Path.join("images", "e2e-sizes-#{System.unique_integer([:positive])}.jpg")
    path = Path.join(Brando.config(:media_path), relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.expand("../../playwright/fixtures/image2.jpg", __DIR__), path)

    Repo.insert!(%Brando.Images.Image{
      path: relative_path,
      status: :processed,
      width: 292,
      height: 173,
      config_target: "default",
      formats: [:jpg],
      sizes: %{}
    })
  end

  # Inserted as rows: the E2E server runs jobs inline when Oban inserts them.
  # The watcher in its pages step, 11 of the run's 14 renders left, and the
  # admin's work at 3 of 14 pages
  defp create_image_sizes_pages do
    alias Brando.Images.SizeRun
    alias BrandoAdmin.Work

    user = get_admin_user()
    run = Ecto.UUID.generate()

    %{task: "recreate_sizes", user_id: user.id, run: run, watch: true, pages: %{"seen" => %{}}}
    |> Brando.Tenant.Job.attach()
    |> Brando.Worker.ImageMaintenance.new(schedule_in: 60)
    |> Repo.insert!()

    for entry_id <- 1..11 do
      %{schema: "Elixir.Brando.Pages.Page", entry_id: 100_000 + entry_id}
      |> Brando.Tenant.Job.attach()
      |> Brando.Worker.EntryRenderer.new(meta: %{"brando_runs" => [run]}, schedule_in: 60)
      |> Ecto.Changeset.delete_change(:unique)
      |> Repo.insert!()
    end

    Work.in_locale(user, fn ->
      Work.start(
        user,
        SizeRun.work_key(),
        Gettext.dgettext(Brando.Gettext, "default", "Updating pages"),
        total: 14,
        open: true,
        timeout: 60_000
      )
    end)

    Work.update(user, SizeRun.work_key(), nil, done: 3)
    user
  end

  # Ends the run `create_image_sizes_pages/0` left, as its watcher's last
  # look does: for a page already open, which hears the work end
  defp end_image_sizes_run(failed_pages) do
    import Ecto.Query, only: [from: 2]

    alias Brando.Images.SizeRun
    alias BrandoAdmin.Work

    user = get_admin_user()
    workers = ["Brando.Worker.ImageMaintenance", "Brando.Worker.EntryRenderer"]
    Repo.delete_all(from(j in Oban.Job, where: j.worker in ^workers))

    # Running, also after another shot ended it
    unless Work.running?(Work.get(user, SizeRun.work_key())),
      do: Work.start(user, SizeRun.work_key(), nil, total: 14, open: true, timeout: 60_000)

    Work.in_locale(user, fn ->
      message = SizeRun.result_message(65, false, 14, failed_pages)

      if failed_pages > 0,
        do: Work.fail(user, SizeRun.work_key(), message),
        else: Work.finish(user, SizeRun.work_key(), message)
    end)

    user
  end

  defp create_database_moved do
    webhook = fn name ->
      Repo.insert!(%Brando.Webhooks.Webhook{
        name: name,
        url: "https://hooks.example.com/#{name}",
        secret_ciphertext: "",
        active: false,
        paused_reason: :manual
      })
    end

    deploy = webhook.("Deploy hook")
    cache = webhook.("Cache purge")

    Repo.insert!(%Brando.Crypto.Marker{
      id: 1,
      value: Brando.Crypto.encrypt("brando", "brando.crypto_marker"),
      host: Brando.Crypto.Marker.host(),
      moved_from: "www.example.com",
      moved_at: DateTime.utc_now(),
      moved_key: "ours",
      paused: [
        %{
          "prefix" => nil,
          "kind" => "webhook",
          "count" => 2,
          "named" => [
            %{"id" => deploy.id, "name" => deploy.name},
            %{"id" => cache.id, "name" => cache.name}
          ]
        },
        %{
          "prefix" => nil,
          "kind" => "notification_route",
          "count" => 1,
          "named" => [%{"id" => 1, "name" => "Editors"}]
        }
      ]
    })

    get_admin_user()
  end

  defp create_encrypted_foreign do
    key =
      Plug.Crypto.KeyGenerator.generate(
        String.duplicate("another installation", 3),
        "brando encrypted value",
        length: 32
      )

    foreign = fn plaintext, context ->
      Plug.Crypto.MessageEncryptor.encrypt(plaintext, context, key, "")
    end

    Repo.insert!(%Brando.Crypto.Marker{
      id: 1,
      value: foreign.("brando", "brando.crypto_marker"),
      host: "www.example.com"
    })

    user =
      Repo.insert!(%Users.User{
        name: "Lost Phone",
        email: "lost-phone@brandocms.com",
        password: Bcrypt.hash_pwd_salt("brandocms"),
        role: :editor,
        language: :en
      })

    Repo.insert!(%Users.Security{
      user_id: user.id,
      totp_secret: foreign.("JBSWY3DPEHPK3PXP", "users.totp_secret:#{user.id}"),
      totp_enabled_at: DateTime.truncate(DateTime.utc_now(), :second)
    })

    hook =
      Repo.insert!(%Brando.Webhooks.Webhook{
        name: "Deploy hook",
        url: "https://hooks.example.com/",
        secret_ciphertext: ""
      })

    Repo.update!(
      Ecto.Changeset.change(hook,
        secret_ciphertext: foreign.("whsec_secret", "webhooks.secret:#{hook.id}")
      )
    )

    get_admin_user()
  end

  defp create_loose_blocks do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    module = Repo.one!(from(m in Brando.Content.Module, order_by: m.id, limit: 1))
    for sequence <- 0..2, do: team_block!(user, module, nil, sequence, [])
    user
  end

  defp team_block!(user, module, parent_id, sequence, vars) do
    %Brando.Content.Block{}
    |> Brando.Content.Block.recursive_block_changeset(
      %{
        "uid" => Utils.generate_uid(),
        "type" => if(parent_id, do: "module_entry", else: "module"),
        "module_id" => module.id,
        "multi" => module.multi,
        "parent_id" => parent_id,
        "sequence" => sequence,
        "creator_id" => user.id,
        "source" => to_string(Pages.Page.Blocks),
        "vars" => vars
      },
      user
    )
    |> Repo.insert!()
  end

  defp create_norwegian_admin_user(role \\ :superuser) do
    user =
      Repo.insert!(%Users.User{
        name: "Norsk administrator",
        email: "norwegian-admin@brandocms.com",
        password: Bcrypt.hash_pwd_salt("brandocms"),
        role: role,
        language: :no,
        config: %Users.UserConfig{content_language: :en}
      })

    {:ok, _} = Brando.Authorization.Migration.run()
    user
  end

  # A page whose gallery block holds one image twice, each placement with its
  # own caption (#3617).
  defp create_repeated_gallery_page do
    {_filename, image} = create_directory_avatar()

    overrides =
      for {placement, caption} <- [{0, "First placement"}, {1, "Second placement"}] do
        %{
          "object_id" => to_string(image.id),
          "object_type" => "image",
          "placement" => placement,
          "title" => "<p>#{caption}</p>",
          "use_default_title" => false
        }
      end

    objects =
      for sequence <- 0..1,
          do: %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence}

    insert_gallery_page("Repeated gallery", "repeated-gallery", objects, overrides)
  end

  # A page with a gallery block of two images in the first of two containers,
  # and a heading in the second.
  defp create_contained_gallery_page do
    objects =
      for sequence <- 0..1 do
        {_filename, image} = create_directory_avatar()
        %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence}
      end

    user = get_admin_user()
    title = %{"type" => "string", "key" => "title", "label" => "Title", "placement" => "content", "value" => "Album"}
    album = objects |> gallery_block([]) |> Map.put("vars", [title])
    heading = %{"type" => "module", "module_id" => Repo.get_by!(Brando.Content.Module, class: "styled-header").id}
    page = insert_gallery_page!("Contained gallery", "contained-gallery")

    for {child, sequence} <- Enum.with_index([album, heading]) do
      [box, child] =
        for params <- [%{"type" => "container"}, child] do
          Map.merge(params, %{
            "uid" => Utils.generate_uid(),
            "creator_id" => user.id,
            "source" => to_string(Pages.Page.Blocks)
          })
        end

      insert_page_block!(page, Map.put(box, "children", [child]), sequence)
    end

    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)
    user
  end

  # A gallery block's video with Loop set On and Controls Off; the rest are
  # Default (#4020)
  defp create_gallery_video_page do
    video =
      Repo.insert!(%Brando.Videos.Video{
        title: "Harbour at dusk",
        type: :external_file,
        source_url: "https://example.com/harbour.mp4",
        config_target: "default",
        width: 1920,
        height: 1080,
        status: :ready,
        creator_id: get_admin_user().id
      })

    overrides = [
      %{
        "object_id" => to_string(video.id),
        "object_type" => "video",
        "loop" => true,
        "use_default_loop" => false,
        "controls" => false,
        "use_default_controls" => false
      }
    ]

    objects = [%Brando.Galleries.GalleryObject{video_id: video.id, sequence: 0}]
    insert_gallery_page("Gallery video", "gallery-video", objects, overrides)
  end

  defp insert_gallery_page(title, uri, gallery_objects, overrides) do
    user = get_admin_user()
    page = insert_gallery_page!(title, uri)

    block =
      Map.merge(gallery_block(gallery_objects, overrides), %{
        "uid" => Utils.generate_uid(),
        "source" => to_string(Pages.Page.Blocks),
        "creator_id" => user.id
      })

    insert_page_block!(page, block, 0)
    {:ok, _} = Blocks.render_entry(Pages.Page, page.id)
    user
  end

  defp insert_gallery_page!(title, uri) do
    Repo.insert!(%Pages.Page{
      title: title,
      uri: uri,
      language: :en,
      status: :published,
      template: "default.html",
      creator_id: get_admin_user().id
    })
  end

  # The content of a "Gallery with Controls" block
  defp gallery_block(gallery_objects, overrides) do
    gallery = Repo.insert!(%Brando.Galleries.Gallery{config_target: "ref:gallery", gallery_objects: gallery_objects})

    %{
      "type" => "module",
      "module_id" => Repo.get_by!(Brando.Content.Module, class: "gallery-controls").id,
      "refs" => [
        %{
          "uid" => Utils.generate_uid(),
          "name" => "gallery",
          "description" => "Image gallery",
          "gallery_id" => gallery.id,
          "data" => %{"type" => "gallery", "data" => %{"gallery_object_overrides" => overrides}}
        }
      ]
    }
  end

  defp insert_page_block!(page, params, sequence) do
    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, get_admin_user())
      |> Repo.insert!()

    Repo.insert!(%Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: sequence})
  end

  defp create_rich_text_vars_page do
    user = create_norwegian_admin_user()

    vars =
      ~w(Første Andre Tredje)
      |> Enum.with_index()
      |> Enum.map(fn {text, index} ->
        %{
          key: "text_#{index}",
          type: :rich_text,
          label: text,
          value: "<p>#{text}</p>",
          placement: :content,
          sequence: index,
          creator_id: user.id
        }
      end)

    {:ok, _page} =
      Pages.create_page(
        %{
          title: "Rich text variables",
          uri: "rich-text-variables",
          language: "en",
          template: "default.html",
          status: :draft,
          vars: vars
        },
        user
      )

    user
  end

  defp create_language_set do
    user = get_admin_user()

    page = fn title, uri, language ->
      Repo.insert!(%Pages.Page{
        title: title,
        uri: uri,
        language: language,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })
    end

    norsk = page.("Om oss", "om-oss", :no)
    english = page.("About us (archive)", "about-us-archive", :en)
    :ok = Pages.Page.Alternate.add(1, norsk.id)
    :ok = Pages.Page.Alternate.add(norsk.id, english.id)
    user
  end

  defp create_revision_panel do
    user = create_norwegian_admin_user()
    {_filename, avatar} = create_directory_avatar()
    author = Repo.get!(Users.User, 1)

    author =
      author
      |> Ecto.Changeset.change(name: "Anne-Kristine Søndergaard", avatar_id: avatar.id)
      |> Repo.update!()

    page = Repo.get!(Pages.Page, 1)
    {:ok, _active} = Revisions.create_revision(page, author)
    {:ok, protected} = Revisions.create_revision(page, author, false)

    Revisions.protect_revision(
      Pages.Page,
      page.id,
      protected.revision,
      true,
      :system
    )

    {:ok, scheduled} = Revisions.create_revision(page, user, false)
    Revisions.mark_revision_scheduled(Pages.Page, page.id, scheduled.revision, true)
    {:ok, _inactive} = Revisions.create_revision(page, :system, false)
    user
  end

  defp create_content_transfer do
    user = get_admin_user()

    module =
      Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Campaign introduction"},
        class: "campaign-introduction",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: "{% ref refs.body %}",
        refs: [
          %Brando.Content.Ref{
            name: "body",
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.TextBlock{
              type: "text",
              data: %Brando.Villain.Blocks.TextBlock.Data{text: ""}
            }
          }
        ],
        vars: []
      })

    [source, destination, _draft] =
      Enum.map(
        [
          {"Campaign launch", "campaign-launch", :published},
          {"Destination page", "destination-page", :published},
          {"Autumn collection: the people, places and stories behind it", "autumn-collection", :draft}
        ],
        fn {title, uri, status} ->
          page =
            Repo.insert!(%Pages.Page{
              title: title,
              meta_title: if(uri == "campaign-launch", do: "A new collection, made with care"),
              meta_description:
                if(uri == "campaign-launch",
                  do: "Discover the people and ideas behind our next collection."
                ),
              uri: uri,
              language: :en,
              status: status,
              template: "default.html",
              creator_id: user.id
            })

          Brando.Content.create_identifier(Pages.Page, page)
          page
        end
      )

    params = %{
      "uid" => Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Pages.Page.Blocks),
      "description" => "Introduction",
      "refs" => [
        %{
          "uid" => Utils.generate_uid(),
          "name" => "body",
          "data" => %{
            "type" => "text",
            "data" => %{"text" => "<p>A considered introduction to our next collection.</p>"}
          }
        }
      ]
    }

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Repo.insert!()

    Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 0}))

    previous =
      params
      |> Map.put("uid", Utils.generate_uid())
      |> put_in(["refs", Access.at(0), "uid"], Utils.generate_uid())
      |> put_in(
        ["refs", Access.at(0), "data", "data", "text"],
        "<p>Discover the stories behind our previous collection.</p>"
      )

    previous =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(previous, user)
      |> Repo.insert!()

    Repo.insert!(
      struct(Pages.Page.Blocks, %{
        entry_id: destination.id,
        block_id: previous.id,
        sequence: 0
      })
    )

    user
  end

  defp create_content_transfer_media do
    user = create_content_transfer()
    alias Brando.{Content, Repo}
    alias Ecto.Changeset

    module = Repo.get_by!(Content.Module, name: %{"en" => "Campaign introduction"})

    [old, replacement, moved] =
      Enum.map(~w(coastal-house.jpg courtyard.jpg collection-detail.jpg), fn name ->
        Repo.insert!(%Brando.Images.Image{
          path: "images/" <> name,
          width: 1200,
          height: 800,
          sizes: %{},
          formats: [:jpg],
          status: :processed,
          config_target: "default",
          creator_id: user.id
        })
      end)

    picture = fn name, label, image, sequence ->
      %Content.Ref{
        name: name,
        description: label,
        image_id: image && image.id,
        sequence: sequence,
        uid: Utils.generate_uid(),
        data: %Brando.Villain.Blocks.PictureBlock{
          type: "picture",
          data: %Brando.Villain.Blocks.PictureBlock.Data{}
        }
      }
    end

    for {name, label, sequence} <- [{"cover", "Hero", 1}, {"detail", "Detail", 2}] do
      picture.(name, label, nil, sequence) |> Map.put(:module_id, module.id) |> Repo.insert!()
    end

    for {uri, cover, detail_here, detail_below} <- [
          {"campaign-launch", replacement, nil, moved},
          {"destination-page", old, moved, nil}
        ] do
      page = Repo.get_by!(Pages.Page, uri: uri)
      join = Repo.get_by!(Pages.Page.Blocks, entry_id: page.id)

      for ref <- [
            picture.("cover", "Hero", cover, 1),
            picture.("detail", "Detail", detail_here, 2)
          ] do
        ref |> Map.put(:block_id, join.block_id) |> Repo.insert!()
      end

      story =
        Repo.insert!(%Content.Block{
          uid: Utils.generate_uid(),
          type: :module,
          module_id: module.id,
          creator_id: user.id,
          source: to_string(Pages.Page.Blocks),
          description: "The details",
          refs: [picture.("detail", "Detail", detail_below, 0)]
        })

      Repo.insert!(struct(Pages.Page.Blocks, %{entry_id: page.id, block_id: story.id, sequence: 1}))
    end

    # A placement-only alt text change should appear next to its image.
    source = Repo.get_by!(Pages.Page, uri: "campaign-launch")
    join = Repo.get_by!(Pages.Page.Blocks, entry_id: source.id, sequence: 0)
    ref = Repo.get_by!(Content.Ref, block_id: join.block_id, name: "cover")
    data = %{ref.data | data: %{ref.data.data | alt: "The courtyard in morning light"}}
    ref |> Changeset.change(data: data) |> Repo.update!()
    user
  end

  defp create_media_upload_module do
    user = get_admin_user()

    module =
      Repo.insert!(%Brando.Content.Module{
        type: :liquid,
        uid: Ecto.UUID.generate(),
        name: %{"en" => "Media attachment", "no" => "Medievedlegg"},
        namespace: %{"en" => "05 LIVE PREVIEW TEST", "no" => "05 LIVE PREVIEW TEST"},
        help_text: %{
          "en" => "File reference and gallery variable",
          "no" => "Filreferanse og gallerivariabel"
        },
        class: "media-attachment",
        multi: false,
        datasource: false,
        code: "{% ref refs.attachment %}",
        refs: [
          %Brando.Content.Ref{
            name: "attachment",
            description: "Download attachment",
            uid: Utils.generate_uid(),
            data: %Brando.Villain.Blocks.FileBlock{
              type: "file",
              data: %Brando.Villain.Blocks.FileBlock.Data{}
            }
          }
        ],
        vars: [
          %Brando.Content.Var{
            type: :gallery,
            key: "media_collection",
            label: "Media collection",
            width: :full,
            placement: :content,
            gallery_allowed_types: [:image, :video],
            creator_id: user.id
          }
        ]
      })

    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    Brando.Content.fetch_module(module.id)
    user
  end

  def user_directory(conn, %{"action" => "create"}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {name, avatar} = create_directory_avatar()

    user = get_admin_user()

    user
    |> Ecto.Changeset.change(
      avatar_id: avatar.id,
      last_seen: ~N[2026-09-07 12:34:00],
      last_login: ~N[2026-09-06 08:15:00]
    )
    |> Repo.update!()
    |> Brando.Cache.Query.evict()

    # Presence fetches run outside the request's SQL sandbox. Populate its user
    # queries here so both editors see the avatar created in this transaction.
    editor = Users.get_user!(%{matches: %{email: "editor@brandocms.com"}})
    ids = [to_string(user.id), to_string(editor.id)]
    Users.get_users_map([to_string(user.id)])
    Users.get_users_map(ids)
    Users.get_users_map(Enum.reverse(ids))

    json(conn, %{name: name})
  end

  def user_directory(conn, %{"action" => "cleanup", "name" => name}) do
    Brando.Cache.Query.evict_schema(Users.User)

    if Regex.match?(~r/^e2e-directory-\d+\.jpg$/, name) do
      File.rm(Path.join([Brando.config(:media_path), "images", name]))
    end

    json(conn, %{ok: true})
  end

  # An editor for the two-factor specs, with an address of their own and no
  # first-login password change. "enabled-user" has two-factor
  # authentication on already: the secret comes back Base32, as the app's
  # setup key, with the recovery codes.
  def two_factor(conn, %{"action" => action}) when action in ["user", "enabled-user"] do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    email = "two-factor-#{System.unique_integer([:positive])}@brandocms.com"
    password = "two factor password"

    {:ok, user} =
      Users.create_user(
        %{
          name: "Two-factor Editor",
          email: email,
          password: password,
          password_confirmation: password,
          language: conn.params["language"] || "en",
          role: :editor,
          active: true,
          config: %{reset_password_on_first_login: false}
        },
        :system
      )

    if action == "enabled-user" do
      secret = TwoFactor.new_secret()

      {:ok, codes} =
        TwoFactor.enable(user, secret, TwoFactor.current_code(secret), proof: password)

      # The code that turned it on is used up; the spec signs in with the current one.
      import Ecto.Query, only: [from: 2]

      Repo.update_all(from(s in Users.Security, where: s.user_id == ^user.id),
        set: [totp_last_step: nil]
      )

      json(conn, %{
        id: user.id,
        email: email,
        password: password,
        secret: Base.encode32(secret, padding: false),
        codes: codes
      })
    else
      json(conn, %{id: user.id, email: email, password: password})
    end
  end

  # Changes an account's role, as a superuser saving the user form does.
  def two_factor(conn, %{"action" => "set-role", "id" => id, "role" => role})
      when role in ~w(user editor admin superuser) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {:ok, user} = Users.update_user(id, %{role: role}, :system)
    json(conn, %{id: user.id, role: user.role})
  end

  # The remote MCP endpoint (Brando.MCP): an administrator with two-factor
  # authentication who may connect tools, and the switch.
  def mcp(conn, %{"action" => "user"}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    email = "mcp-#{System.unique_integer([:positive])}@brandocms.com"
    password = "mcp connect password"

    {:ok, user} =
      Users.create_user(
        %{
          name: "MCP Admin",
          email: email,
          password: password,
          password_confirmation: password,
          language: conn.params["language"] || "en",
          role: :admin,
          active: true,
          config: %{reset_password_on_first_login: false}
        },
        :system
      )

    secret = TwoFactor.new_secret()

    {:ok, _codes} =
      TwoFactor.enable(user, secret, TwoFactor.current_code(secret), proof: password)

    import Ecto.Query, only: [from: 2]

    Repo.update_all(from(s in Users.Security, where: s.user_id == ^user.id),
      set: [totp_last_step: nil]
    )

    json(conn, %{
      id: user.id,
      email: email,
      password: password,
      secret: Base.encode32(secret, padding: false),
      client_id: E2eProject.MCPClient.client_id()
    })
  end

  def mcp(conn, %{"action" => "enable"}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {:ok, admin} = Users.get_user(%{matches: %{email: "admin@brandocms.com"}})
    tenant = MCP.tenant(nil, nil)
    :ok = MCP.set_enabled(tenant, true, admin)
    json(conn, %{resource: MCP.resource(tenant)})
  end

  # A connection of the user `email` (from "user"), made through the consent
  # screen's own functions, for a spec that calls tools without signing in
  # as that user: its token, its live page, and a page for it to propose to.
  def mcp(conn, %{"action" => "connect", "email" => email}) do
    allow_sandbox(conn)
    user = Users.get_user!(%{matches: %{email: email}})
    tenant = MCP.tenant(nil, nil)
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)
    redirect_uri = "http://127.0.0.1:43123/callback"

    params = %{
      "response_type" => "code",
      "client_id" => E2eProject.MCPClient.client_id(),
      "redirect_uri" => redirect_uri,
      "code_challenge" => challenge,
      "code_challenge_method" => "S256",
      "state" => "e2e",
      "scope" => "content",
      "resource" => MCP.resource(tenant)
    }

    {:ok, request} = OAuth.validate(params, user)
    {:ok, url} = OAuth.approve(request, user)
    %{"code" => code} = URI.decode_query(URI.parse(url).query)

    {:ok, tokens} =
      OAuth.token(
        %{
          "grant_type" => "authorization_code",
          "code" => code,
          "code_verifier" => verifier,
          "client_id" => E2eProject.MCPClient.client_id(),
          "redirect_uri" => redirect_uri
        },
        tenant
      )

    import Ecto.Query, only: [from: 2]

    grant =
      Repo.one!(
        from(g in MCP.Grant,
          where: g.user_id == ^user.id,
          order_by: [desc: g.id],
          limit: 1
        )
      )

    {:ok, page} =
      Pages.create_page(
        %{
          title: "MCP live page",
          uri: "mcp-live-page",
          language: "en",
          template: "default.html",
          status: :draft
        },
        user
      )

    json(conn, %{
      access_token: tokens["access_token"],
      watch_path: MCP.Watch.path(grant),
      page_id: page.id
    })
  end

  # Figma cannot be reached from here: the live page hears an import of
  # four new library images, the first reused, as
  # `brando_figma_import_images` tells it.
  def mcp(conn, %{"action" => "watch-import", "watch_path" => path}) do
    allow_sandbox(conn)
    grant_id = path |> String.split("/") |> List.last() |> String.to_integer()

    images = for _ <- 1..4, do: create_sized_portrait().id

    details = %{
      "tool" => "brando_figma_import_images",
      "ok" => true,
      "duration_ms" => 2_400,
      "output" => %{"frame" => "Case – Tipping", "images" => length(images)},
      "folder" => "figma/case-tipping",
      "images" =>
        images
        |> Enum.with_index()
        |> Enum.map(fn {id, i} -> %{"id" => id, "reused" => i == 0} end)
    }

    MCP.Watch.finished(grant_id, "e2e-import", details, {:error, :fixture})
    json(conn, %{images: images})
  end

  def collaborative_text(conn, %{"action" => "on"}) do
    Application.put_env(:brando, :collaborative_text, true)
    send_resp(conn, 200, "")
  end

  def collaborative_text(conn, %{"action" => "off"}) do
    Application.delete_env(:brando, :collaborative_text)
    send_resp(conn, 200, "")
  end

  def collaborative_text(conn, %{"action" => "stored", "id" => id, "entry" => entry}) do
    schema = %{"page" => Pages.Page, "module_set" => Brando.Content.ModuleSet}
    json(conn, Map.take(Repo.get!(Map.fetch!(schema, entry), id), [:title, :uri]))
  end

  def collaborative_text(conn, %{"action" => "stored", "id" => id}) do
    project = Repo.get!(E2eProject.Projects.Project, id)
    json(conn, Map.take(project, [:title, :introduction]))
  end

  def collaborative_text(conn, %{"action" => "restore", "id" => id, "introduction" => html}) do
    project =
      E2eProject.Projects.Project
      |> Repo.get!(id)
      |> Ecto.Changeset.change(introduction: html)
      |> Repo.update!()

    :ok = Brando.EditSession.sync_saved(project)
    json(conn, %{introduction: Repo.reload!(project).introduction})
  end

  def collaborative_text(conn, %{"action" => "memory", "id" => id}) do
    page = Brando.Repo.get!(Pages.Page, id)
    pid = Brando.EditSession.whereis(Brando.EditSession.ref_for(page))
    :erlang.garbage_collect(pid)
    {:memory, bytes} = Process.info(pid, :memory)
    state = :sys.get_state(pid)
    snapshots = if state.text, do: Enum.sum(for {_, %{snapshot: data}} <- state.text.fields, do: byte_size(data)), else: 0
    json(conn, %{bytes: bytes, snapshots: snapshots, document: not is_nil(state.text && state.text.doc)})
  end

  # Pages as synchronized translations, which have a trash (the SyncTest
  # article deletes for real). Application env outlives the sandbox, so a spec
  # that turns it on turns it off again after each test.
  def synchronized_pages(conn, %{"action" => "on"}) do
    unless Application.get_env(:e2e_project, :synchronized_pages_previous),
      do:
        Application.put_env(
          :e2e_project,
          :synchronized_pages_previous,
          {Application.get_env(:brando, Pages.Page)}
        )

    previous = Application.get_env(:brando, Pages.Page) || []

    Application.put_env(
      :brando,
      Pages.Page,
      Keyword.put(previous, :translatable, mode: :synchronized)
    )

    send_resp(conn, 200, "")
  end

  def synchronized_pages(conn, %{"action" => "off"}) do
    case Application.get_env(:e2e_project, :synchronized_pages_previous) do
      {nil} -> Application.delete_env(:brando, Pages.Page)
      {previous} -> Application.put_env(:brando, Pages.Page, previous)
      nil -> :ok
    end

    Application.delete_env(:e2e_project, :synchronized_pages_previous)
    send_resp(conn, 200, "")
  end

  # A published English page, "Team", the source of a published Norwegian
  # translation, "Laget" (#3926), with pages synchronized
  # (`synchronized_pages/2`)
  def translated_page(conn, _params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()

    {:ok, source} =
      Pages.create_page(
        %{
          title: "Team",
          uri: "team",
          language: "en",
          template: "default.html",
          status: :published
        },
        user
      )

    {:ok, target} = Brando.Translations.create_target(Pages.Page, source.id, :no, user)

    {:ok, target} =
      Pages.update_page(target.id, %{title: "Laget", status: :published}, user)

    json(conn, %{source_id: source.id, target_id: target.id})
  end

  # AI for the actions declared on fields, answered by a fake model
  # (E2eProject.FieldActionModel). Application env outlives the sandbox, so a
  # spec that turns it on turns it off again after each test.
  def field_ai(conn, %{"action" => "on"}) do
    previous = Application.get_env(:brando, Brando.AI)

    unless Application.get_env(:e2e_project, :field_ai_previous),
      do: Application.put_env(:e2e_project, :field_ai_previous, {previous})

    Application.put_env(:brando, Brando.AI,
      enabled: true,
      models: [default: "e2e:field-actions"],
      providers: [e2e: [api_key: "e2e-fake"]],
      client: E2eProject.FieldActionModel
    )

    send_resp(conn, 200, "")
  end

  # The model as `on`, answering Translate with AI after a few seconds, so
  # a screenshot can show a run in progress
  def field_ai(conn, %{"action" => "slow"} = params) do
    Application.put_env(:e2e_project, :field_ai_delay, 4_000)
    field_ai(conn, %{params | "action" => "on"})
  end

  def field_ai(conn, %{"action" => "off"}) do
    Application.delete_env(:e2e_project, :field_ai_delay)

    case Application.get_env(:e2e_project, :field_ai_previous) do
      {nil} -> Application.delete_env(:brando, Brando.AI)
      {previous} -> Application.put_env(:brando, Brando.AI, previous)
      nil -> :ok
    end

    Application.delete_env(:e2e_project, :field_ai_previous)

    # A module whose Write with AI a spec turned on is rolled back with the
    # sandbox, but the module cache would keep it on for the next spec.
    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    send_resp(conn, 200, "")
  end

  # An image in the library with its file on disk and no alt text, for
  # "Suggest alt text" with the fake model (`/e2e/field-ai/on`).
  # Reports BrandoAdmin.Work for the admin, as a job would. The work registry
  # is not in the SQL sandbox: specs use keys of their own and end their work.
  def work(conn, %{"action" => action, "key" => key} = params)
      when action in ~w(start update advance finish fail) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = Users.get_user!(%{matches: %{email: params["email"] || "admin@brandocms.com"}})
    message = params["message"]

    case action do
      "start" ->
        BrandoAdmin.Work.start(user, key, message,
          total: params["total"],
          percent: params["percent"]
        )

      "update" ->
        BrandoAdmin.Work.update(user, key, message, percent: params["percent"])

      "advance" ->
        BrandoAdmin.Work.advance(user, key)

      "finish" ->
        BrandoAdmin.Work.finish(user, key, message)

      "fail" ->
        BrandoAdmin.Work.fail(user, key, message)
    end

    BrandoAdmin.Work.Registry.sync()
    send_resp(conn, 200, "")
  end

  # Server text that admin pages must show as text (sec/admin-text-sinks).
  # The spec sends the values. The colour is written past the changeset that
  # now refuses it, as older data could hold it.
  def text_sinks(conn, %{"action" => "user-name", "email" => email, "name" => name}) do
    allow_sandbox(conn)
    user = Users.get_user!(%{matches: %{email: email}})
    # Through the context, so presence and caches see the new name
    {:ok, _} = Users.update_user(user, %{name: name}, :system, show_notification: false)
    send_resp(conn, 200, "")
  end

  def text_sinks(conn, %{"action" => "color-image", "color" => color}) do
    allow_sandbox(conn)
    {_name, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(config_target: "default", dominant_color: color)
      |> Repo.update!()

    json(conn, %{id: image.id})
  end

  # What image processing and saves report through the user channel
  def text_sinks(conn, %{"action" => "progress"} = params) do
    allow_sandbox(conn)
    user = get_admin_user()

    BrandoAdmin.Progress.show(user.id)

    BrandoAdmin.Progress.update(user.id, params["status"], %{
      key: params["key"],
      percent: 10,
      filename: params["filename"]
    })

    BrandoAdmin.ProgressPopup.send_to(user, params["popup"])
    send_resp(conn, 200, "")
  end

  defp allow_sandbox(conn) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
  end

  # Media as an upload leaves it once processed, for specs whose subject is
  # not the upload. "files" names files in playwright/fixtures, and "type"
  # what each becomes: a processed image (its sizes made by Brando's image
  # processing once per server run, then copied), an image in one gallery, a
  # video record with no file, or a file in the file library. With "entry"
  # (`{"schema", "id"}`), the asset field the config target names takes the
  # image, the video or the gallery.
  def seeded_media(conn, %{"type" => type, "config_target" => target, "files" => names} = params) do
    if is_list(names) and names != [] and Enum.all?(names, &(&1 in seedable_fixtures())) do
      seed_media(conn, type, target, names, params)
    else
      conn |> put_status(422) |> json(%{error: "files must name files in playwright/fixtures"})
    end
  end

  @seed_fixtures Path.expand("../../playwright/fixtures", __DIR__)

  defp seedable_fixtures do
    @seed_fixtures |> File.ls!() |> Enum.filter(&File.regular?(Path.join(@seed_fixtures, &1)))
  end

  defp seed_media(conn, type, target, names, params) do
    allow_sandbox(conn)
    user = get_admin_user()
    seed = &seed_asset(type, target, &1, user)
    # A gallery can hold one image twice
    seeded = if type == "gallery", do: names |> Enum.uniq() |> Map.new(&{&1, seed.(&1)}), else: %{}
    assets = Enum.map(names, &(seeded[&1] || seed.(&1)))
    asset = if type == "gallery", do: seed_gallery(target, assets), else: hd(assets)

    with %{"schema" => schema, "id" => id} <- params["entry"] do
      [_type, _schema, field] = String.split(target, ":")
      module = Brando.Assets.ConfigTarget.schema_module!(schema)

      module
      |> Repo.get!(id)
      |> Ecto.Changeset.change(%{String.to_existing_atom(field <> "_id") => asset.id})
      |> Repo.update!()
    end

    json(conn, %{id: asset.id, assets: Enum.map(assets, &seeded_json/1)})
  end

  defp seed_asset(type, target, name, _user) when type in ["image", "gallery"] do
    {cfg, resolved_target} = Brando.Uploads.resolve_image_config(target)
    root = "e2e-seeded-#{System.unique_integer([:positive])}"
    processed = processed_fixture(name, cfg)

    # Each size's files (one per format) under this image's own name
    copy = fn from, folder ->
      to = Path.join([cfg.upload_path, folder, root <> Path.extname(from)])
      File.mkdir_p!(Path.dirname(ImageUtils.media_path(to)))

      for file <- Path.wildcard(Path.rootname(ImageUtils.media_path(from)) <> ".*") do
        File.cp!(file, Path.rootname(ImageUtils.media_path(to)) <> Path.extname(file))
      end

      to
    end

    Repo.insert!(%Brando.Images.Image{
      path: copy.(processed.path, ""),
      sizes: Map.new(processed.sizes, fn {size, from} -> {size, copy.(from, size)} end),
      width: processed.width,
      height: processed.height,
      formats: processed.formats,
      status: :processed,
      config_target: resolved_target
    })
  end

  defp seed_asset("video", target, name, _user) do
    {_cfg, resolved_target} = Brando.Uploads.resolve_video_config(target)

    Repo.insert!(%Brando.Videos.Video{
      type: :external_file,
      title: name,
      source_url: "https://example.com/#{name}",
      status: :ready,
      config_target: resolved_target
    })
  end

  defp seed_asset("file", target, name, user) do
    {cfg, resolved_target} = Brando.Uploads.resolve_file_config(target)
    filename = "e2e-seeded-#{System.unique_integer([:positive])}-#{name}"
    path = Path.join([Brando.config(:media_path), cfg.upload_path, filename])
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.join(@seed_fixtures, name), path)

    {:ok, file} =
      Brando.Files.create_file(
        %{
          filename: filename,
          title: filename,
          filesize: File.stat!(path).size,
          mime_type: MIME.from_path(name),
          config_target: resolved_target
        },
        user
      )

    file
  end

  # The fixture `name` with the sizes and formats of `cfg`, processed by
  # Brando once per server run (or again if the media folder was cleared)
  defp processed_fixture(name, cfg) do
    key = {__MODULE__, :processed_fixture, name, cfg.sizes, cfg.formats}
    processed = :persistent_term.get(key, nil)

    if processed &&
         Enum.all?(
           [processed.path | Map.values(processed.sizes)],
           &File.exists?(ImageUtils.media_path(&1))
         ) do
      processed
    else
      path = Path.join(["e2e-seeded-fixtures", Integer.to_string(:erlang.phash2(key)), name])
      File.mkdir_p!(Path.dirname(ImageUtils.media_path(path)))
      File.cp!(Path.join(@seed_fixtures, name), ImageUtils.media_path(path))
      {:ok, image} = Image.open(ImageUtils.media_path(path))

      source = %Brando.Images.Image{
        id: 0,
        path: path,
        width: Image.width(image),
        height: Image.height(image)
      }

      {:ok, operations} = Brando.Images.Operations.create(source, cfg, :system)
      {:ok, %{0 => result}} = Brando.Images.Operations.perform(operations, :system, silent: true)

      processed = %{
        path: path,
        sizes: result.sizes,
        formats: result.formats,
        width: source.width,
        height: source.height
      }

      :persistent_term.put(key, processed)
      processed
    end
  end

  defp seed_gallery(target, images) do
    Repo.insert!(%Brando.Galleries.Gallery{
      config_target: target,
      gallery_objects:
        images
        |> Enum.with_index()
        |> Enum.map(fn {image, sequence} ->
          %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence}
        end)
    })
  end

  defp seeded_json(%Brando.Images.Image{} = image) do
    image
    |> Map.take([:id, :path, :width, :height, :config_target])
    |> Map.put(:url, Utils.media_url(image.path))
  end

  defp seeded_json(%Brando.Files.File{} = file),
    do: %{id: file.id, filename: file.filename, url: Utils.media_url(file)}

  defp seeded_json(asset), do: %{id: asset.id}

  def alt_text_image(conn, _params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {_name, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(
        config_target: "default",
        title: %{"en" => "Ferries", "no" => "Ferjer"}
      )
      |> Repo.update!()

    json(conn, %{id: image.id})
  end

  def image_creator(conn, %{"image_id" => image_id}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {name, avatar} = create_directory_avatar()

    # Keep the active user's row unlocked: presence records their departure on
    # reload outside the test transaction. Use a separate image contributor.
    creator =
      Repo.insert!(%Users.User{
        name: "Image contributor",
        email: name <> "@brandocms.com",
        avatar_id: avatar.id
      })

    Repo.get!(Brando.Images.Image, image_id)
    |> Ecto.Changeset.change(creator_id: creator.id)
    |> Repo.update!()

    json(conn, %{name: name})
  end

  # A Norwegian source article with one block and one linked item, an English
  # translation of both, and a source change that leaves the translation a
  # pending version: a new block to translate and a new year.
  # The source changes again while its translation is open in the editor.
  # With `source_only`, just the source with its block, for the admin to
  # translate. With `replace_block`, the source's change drops its block and
  # adds another instead of adding one.
  def synchronized_translation(conn, %{"source_id" => source_id, "year" => year} = params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    alias E2eProject.SyncTest

    # `add_block`: the source also gets a block with this text, at the end
    if text = params["add_block"] do
      {:ok, before} =
        SyncTest.get_article(%{
          matches: %{id: String.to_integer(source_id)},
          preload: Brando.Blueprint.preloads_for(E2eProject.SyncTest.Article)
        })

      [%{block: %{module_id: module_id}} | _] = before.entry_blocks

      block =
        %Brando.Content.Block{}
        |> Brando.Content.Block.recursive_block_changeset(
          %{
            "uid" => Utils.generate_uid(),
            "type" => "module",
            "module_id" => module_id,
            "creator_id" => user.id,
            "source" => to_string(E2eProject.SyncTest.Article.Blocks),
            "refs" => [
              %{
                "uid" => Utils.generate_uid(),
                "name" => "body",
                "data" => %{"type" => "text", "data" => %{"text" => "<p>#{text}</p>"}}
              }
            ]
          },
          user
        )
        |> Repo.insert!()

      Repo.insert!(
        struct(E2eProject.SyncTest.Article.Blocks, %{
          entry_id: before.id,
          block_id: block.id,
          sequence: length(before.entry_blocks)
        })
      )
    end

    {:ok, _} =
      SyncTest.update_article(
        String.to_integer(source_id),
        %{year: String.to_integer(year)},
        user
      )

    {:ok, source} =
      SyncTest.get_article(%{
        matches: %{id: String.to_integer(source_id)},
        preload: Brando.Blueprint.preloads_for(E2eProject.SyncTest.Article)
      })

    Brando.Translations.source_saved(source)
    json(conn, %{ok: true})
  end

  def synchronized_translation(conn, params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    alias E2eProject.SyncTest
    alias E2eProject.SyncTest.Article

    {:ok, module} =
      Brando.Content.create_module(
        %{
          name: %{"en" => "Sync text", "no" => "Synk-tekst"},
          namespace: %{"en" => "Sync", "no" => "Synk"},
          help_text: %{"en" => "", "no" => ""},
          class: "sync-text",
          code: "<div>{% ref refs.body %}</div>",
          refs: [
            %{
              name: "body",
              uid: Utils.generate_uid(),
              data: %{type: "text", data: %{text: ""}}
            }
          ],
          vars: []
        },
        user
      )

    {:ok, source} =
      SyncTest.create_article(
        %{
          title: "Kilden",
          slug: "kilden",
          # An English source for a listing in the content language, English
          language: params["source_language"] || "no",
          status: "published",
          year: 2020,
          items: [%{label: "Mer", link: "/mer"}],
          # Rich texts in a subform's rows (translate-with-ai.spec.js,
          # rich-text-rows.spec.js): one, or a row per text in `quotes`
          quotes: synchronized_quotes(params)
        },
        user
      )

    add_sync_block = fn article, text, sequence ->
      block =
        %Brando.Content.Block{}
        |> Brando.Content.Block.recursive_block_changeset(
          %{
            "uid" => Utils.generate_uid(),
            "type" => "module",
            "module_id" => module.id,
            "creator_id" => user.id,
            "source" => to_string(Article.Blocks),
            "refs" => [
              %{
                "uid" => Utils.generate_uid(),
                "name" => "body",
                "data" => %{"type" => "text", "data" => %{"text" => "<p>#{text}</p>"}}
              }
            ]
          },
          user
        )
        |> Repo.insert!()

      Repo.insert!(struct(Article.Blocks, %{entry_id: article.id, block_id: block.id, sequence: sequence}))
    end

    add_sync_block.(source, "Første avsnitt", 0)

    if params["source_only"],
      do: json(conn, %{source_id: source.id, quote_uids: Enum.map(source.quotes, & &1.uid)}),
      else: translate_synchronized(conn, source, user, add_sync_block, params)
  end

  defp synchronized_quotes(%{"quotes" => texts}) when is_list(texts),
    do: Enum.map(texts, &%{text: "<p>#{&1}</p>"})

  defp synchronized_quotes(%{"rich_quote" => quote}) when quote not in [nil, ""],
    do: [%{text: "<p>Sitatet</p>"}]

  defp synchronized_quotes(_params), do: []

  defp translate_synchronized(conn, source, user, add_sync_block, params) do
    alias E2eProject.SyncTest
    alias E2eProject.SyncTest.Article

    # Translated below, past the editor: nothing of the copy is marked to
    # translate, so only the source's changes raise work.
    {:ok, target} =
      Brando.Translations.create_target(Article, source.id, :en, user, mark_translate: false)

    # Translate the copy.
    {:ok, loaded} =
      SyncTest.get_article(%{
        matches: %{id: target.id},
        preload: Brando.Blueprint.preloads_for(Article)
      })

    text = if params["text_links"], do: text_links_paragraph(user), else: "<p>First paragraph</p>"

    for join <- loaded.entry_blocks, ref <- Repo.preload(join.block, :refs).refs do
      ref
      |> Ecto.Changeset.change(data: %{ref.data | data: %{ref.data.data | text: text}})
      |> Repo.update!()
    end

    for item <- Repo.preload(loaded, :items, force: true).items do
      item |> Ecto.Changeset.change(label: "More") |> Repo.update!()
    end

    {:ok, _} =
      SyncTest.update_article(target.id, %{title: "The source", slug: "the-source"}, user)

    # The source changes.
    if params["replace_block"] do
      for join <- Repo.preload(source, :entry_blocks, force: true).entry_blocks do
        Repo.delete!(join)
        Repo.delete!(%Brando.Content.Block{id: join.block_id})
      end

      add_sync_block.(source, "Nytt avsnitt", 0)
    else
      add_sync_block.(source, "Nytt avsnitt", 1)
    end

    {:ok, _} = SyncTest.update_article(source.id, %{year: 2024}, user)

    {:ok, source} =
      SyncTest.get_article(%{
        matches: %{id: source.id},
        preload: Brando.Blueprint.preloads_for(Article)
      })

    Brando.Translations.source_saved(source)

    json(conn, %{source_id: source.id, target_id: target.id})
  end

  # The translated text with links to two Norwegian articles: one with an
  # English version, which the sync repoints, one without, which waits
  defp text_links_paragraph(user) do
    import Ecto.Query, only: [from: 2]
    alias E2eProject.SyncTest.Article

    linked = fn title, language ->
      {:ok, entry} =
        E2eProject.SyncTest.create_article(
          %{
            title: title,
            slug: Utils.slugify(title),
            language: language,
            status: "published",
            year: 2020
          },
          user
        )

      {:ok, %{id: id}} = Brando.Content.create_identifier(Article, entry)
      url = "/#{language}/#{entry.slug}"

      Repo.update_all(from(i in Brando.Content.Identifier, where: i.id == ^id),
        set: [url: url]
      )

      {entry, ~s(href="#{url}" data-identifier-id="#{id}")}
    end

    {studio, studio_link} = linked.("Om studioet", "no")
    {studio_en, _} = linked.("About the studio", "en")
    :ok = Article.Alternate.add(studio.id, studio_en.id)
    {_team, team_link} = linked.("Teamet", "no")

    ~s(<p>First paragraph, <a #{studio_link}>about the studio</a> and <a #{team_link}>the team</a></p>)
  end

  # A Norwegian source article with one block whose media refs are all empty
  # but one picture, and an English synchronized translation of it. The block
  # also has a one-line and a multi-line variable with the default layout.
  # With `filled=true` the gallery and file refs hold media too, and
  # the block has an image, a file and a gallery variable, all filled.
  def synchronized_translation_refs(conn, params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    filled? = params["filled"] == "true"
    alias E2eProject.SyncTest
    alias E2eProject.SyncTest.Article

    ref_specs = [
      {"cover", "Override image", "media", %{"available_blocks" => ["picture", "video"]}},
      {"photo", "Photo", "picture", %{}},
      {"chosen", "Chosen photo", "picture", %{}},
      {"slides", "Slides", "gallery", %{}},
      {"attachment", "Attachment", "file", %{}},
      {"icon", "Icon", "svg", %{}}
    ]

    ref = fn {name, description, type, data} ->
      %{
        "name" => name,
        "description" => description,
        "uid" => Utils.generate_uid(),
        "data" => %{"type" => type, "data" => data}
      }
    end

    var_specs = [
      %{
        "type" => "string",
        "key" => "title",
        "label" => %{"en" => "Title"},
        "sequence" => 0,
        "value" => "Harbour at dawn"
      },
      %{
        "type" => "text",
        "key" => "meta",
        "label" => %{"en" => "Meta"},
        "sequence" => 1,
        "value" => "Shot from the north pier.\nFilm, 35 mm."
      }
    ]

    media_var_specs =
      if filled? do
        for {{type, key, label}, sequence} <-
              Enum.with_index(
                [
                  {"image", "hero", "Hero"},
                  {"file", "brochure", "Brochure"},
                  {"gallery", "album", "Album"}
                ],
                2
              ) do
          %{"type" => type, "key" => key, "label" => %{"en" => label}, "sequence" => sequence}
        end
      else
        []
      end

    var_specs = var_specs ++ media_var_specs

    {:ok, module} =
      Brando.Content.create_module(
        %{
          name: %{"en" => "Sync media", "no" => "Synk-media"},
          namespace: %{"en" => "Sync", "no" => "Synk"},
          help_text: %{"en" => "", "no" => ""},
          class: "sync-media",
          code: """
          <div>{{ title }}{% ref refs.cover %}{% ref refs.photo %}{% ref refs.chosen %}{% ref refs.slides %}{% ref refs.attachment %}{% ref refs.icon %}</div>
          """,
          refs: Enum.map(ref_specs, ref),
          vars: var_specs
        },
        user
      )

    {_name, image} = create_directory_avatar()
    # Every size a block or a variable shows, so their previews load
    sizes = Map.new(~w(largest large medium small smallest thumb), &{&1, image.path})
    image = Repo.update!(Ecto.Changeset.change(image, sizes: sizes))

    {:ok, source} =
      SyncTest.create_article(
        %{
          title: "Mediakilden",
          slug: "mediakilden",
          language: "no",
          status: "published",
          year: 2020
        },
        user
      )

    gallery = fn ->
      Repo.insert!(%Brando.Galleries.Gallery{
        config_target: "default",
        gallery_objects:
          for(
            sequence <- 0..1,
            do: %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence}
          )
      })
    end

    file = fn ->
      Repo.insert!(%Brando.Files.File{
        filename: "harbour-guide.pdf",
        mime_type: "application/pdf",
        filesize: 120_000,
        config_target: "default",
        creator_id: user.id
      })
    end

    refs =
      Enum.map(ref_specs, fn {name, _, _, _} = spec ->
        ref = Map.put(ref.(spec), "image_id", if(name == "chosen", do: image.id))

        case {filled?, name} do
          {true, "slides"} -> Map.put(ref, "gallery_id", gallery.().id)
          {true, "attachment"} -> Map.put(ref, "file_id", file.().id)
          _ -> ref
        end
      end)

    vars =
      Enum.map(var_specs, fn
        %{"key" => "hero"} = var -> Map.put(var, "image_id", image.id)
        %{"key" => "brochure"} = var -> Map.put(var, "file_id", file.().id)
        %{"key" => "album"} = var -> Map.put(var, "gallery_id", gallery.().id)
        var -> var
      end)

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Article.Blocks),
          "refs" => refs,
          "vars" => vars
        },
        user
      )
      |> Repo.insert!()

    Repo.insert!(struct(Article.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 0}))

    {:ok, target} = Brando.Translations.create_target(Article, source.id, :en, user)

    json(conn, %{source_id: source.id, target_id: target.id})
  end

  def admin_workspaces(conn, _params) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    owner = get_admin_user()
    alias BrandoAdmin.Images.FolderBrowser
    {:ok, cfg} = Brando.Videos.get_config_for(%{config_target: "default"})
    scope = FolderBrowser.scope_for(cfg.upload_path)
    {:ok, _} = FolderBrowser.create_folder("Campaigns", scope)
    folder_id = FolderBrowser.folder_id_for("Campaigns", scope)

    for {title, folder} <- [
          {"Launch%20film.mp4", nil},
          {"Studio tour", nil},
          {"Campaign film", folder_id}
        ] do
      Repo.insert!(%Brando.Videos.Video{
        title: title,
        type: :external_file,
        source_url: "https://example.com/Launch%20film.mp4?signature=private-query",
        width: 1920,
        height: 1080,
        duration: "00:31",
        config_target: "default",
        creator_id: owner.id,
        folder_id: folder
      })
    end

    for {title, status} <- [{"Summer collection", :published}, {"Studio notes", :draft}] do
      page =
        Repo.insert!(%Pages.Page{
          title: title,
          uri: String.downcase(String.replace(title, " ", "-")),
          language: :en,
          status: status,
          creator_id: owner.id
        })

      Repo.insert!(%Brando.Content.Identifier{
        schema: Pages.Page,
        entry_id: page.id,
        title: title,
        status: status,
        language: :en,
        updated_at: DateTime.utc_now(:second)
      })
    end

    json(conn, %{folder_id: folder_id})
  end

  defp create_directory_avatar do
    name = "e2e-directory-#{System.unique_integer([:positive])}.jpg"
    relative_path = Path.join("images", name)
    path = Path.join(Brando.config(:media_path), relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.expand("../../playwright/fixtures/image2.jpg", __DIR__), path)

    avatar =
      Repo.insert!(%Brando.Images.Image{
        path: relative_path,
        status: :processed,
        width: 292,
        height: 173,
        config_target: "image:Brando.Users.User:avatar",
        formats: [:jpg],
        sizes: %{"thumb" => relative_path, "small" => relative_path}
      })

    {name, avatar}
  end

  # Four alt text suggestions: an image in a case's folder shown by one
  # project, one shown by six, one in a deep folder and shown nowhere, and
  # one in no folder and shown nowhere.
  defp create_alt_text_context do
    user = get_admin_user()

    acme = BrandoAdmin.Images.FolderBrowser.folder_id_for("cases/acme-rebrand", "images")

    deep =
      BrandoAdmin.Images.FolderBrowser.folder_id_for(
        "clients/nordic-shipping-company/annual-report-2026/print-and-digital-campaign",
        "images"
      )

    image = fn folder_id, title ->
      {_name, image} = create_directory_avatar()

      image =
        image
        |> Ecto.Changeset.change(config_target: "default", folder_id: folder_id)
        |> Repo.update!()

      Repo.insert!(%Brando.SEO.Suggestion{
        schema: inspect(Brando.Images.Image),
        entry_id: image.id,
        language: to_string(Brando.Languages.default_language()),
        field: :alt,
        title: title,
        values: %{
          "en" => "Business cards with a green logo on white",
          "no" => "Visittkort med grønn logo på hvitt"
        },
        status: :pending
      })

      image
    end

    project = fn title, language, image_id ->
      project =
        Repo.insert!(%E2eProject.Projects.Project{
          title: title,
          slug: "alt-#{System.unique_integer([:positive])}",
          language: language,
          status: :published,
          creator_id: user.id,
          listing_image_id: image_id
        })

      Brando.Content.create_identifier(E2eProject.Projects.Project, project)
    end

    once = image.(acme, "acme-cards.jpg")
    project.("Acme rebrand", :en, once.id)

    many = image.(acme, "acme-signage.jpg")

    for {title, language} <- [
          {"Acme rebrand", :en},
          {"Acme ny profil", :no},
          {"Selected work 2026", :en},
          {"Utvalgte arbeider", :no},
          {"Wayfinding for Acme headquarters", :en},
          {"Annual report", :en}
        ],
        do: project.(title, language, many.id)

    image.(deep, "report-spread.jpg")
    image.(nil, "loose-upload.jpg")
    user
  end

  defp create_figma_guidance do
    admin = get_admin_user()
    first = "The frame's top text is the heading and intro fields."
    {:ok, _} = Brando.AI.Agent.Guidance.save(first, admin, kind: :figma)

    {:ok, _} =
      Brando.AI.Agent.Guidance.save(
        """
        - The frame's top text is the entry's Title and Introduction fields, not a Text module.
        - The mono credits at the bottom go in Credits.
        - The listing image is on the projects overview frame, not the project's own.
        - Header and footer are page chrome: leave them out.
        """,
        admin,
        kind: :figma
      )

    admin
  end

  defp create_figma_app(connection) do
    admin = get_admin_user()
    tenant = MCP.tenant(nil, nil)

    :ok =
      MCP.put_figma_token(tenant, "figd_e2e-pasted-token-7d3f", admin, expires_on: Date.add(Date.utc_today(), 60))

    :ok =
      Brando.Figma.OAuth.put_app(
        tenant,
        "e2e-figma-client-id-Q8wz",
        "e2e-figma-client-secret",
        admin
      )

    if connection do
      # As Brando.Figma.OAuth stores a connection, without asking Figma
      context = &"mcp.figma_#{&1}:0:0"

      Repo.update_all(MCP.setting_query(tenant),
        set: [
          figma_oauth_access_token: Brando.Crypto.encrypt("e2e-access", context.(:access_token)),
          figma_oauth_refresh_token: Brando.Crypto.encrypt("e2e-refresh", context.(:refresh_token)),
          figma_oauth_expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second),
          figma_oauth_handle: "Ada Designer",
          figma_oauth_connected_at: DateTime.utc_now(),
          figma_oauth_connected_by_id: admin.id,
          figma_oauth_needs_reconnect: connection == :needs_reconnect
        ]
      )
    end

    admin
  end

  def get_admin_user do
    Users.get_user!(%{matches: %{email: "admin@brandocms.com"}})
  end

  # Only routed in the sandbox application. Browser tests use the real editor
  # for capture/restore; this injects failures that an editor cannot create.
  def drafts(conn, %{"action" => "media-state", "schema" => type, "entry_id" => id}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)

    schema =
      case type do
        "project" -> E2eProject.Projects.Project
        "page" -> Pages.Page
      end

    entry_id = if id == "new", do: nil, else: String.to_integer(id)

    entry =
      if entry_id do
        {:ok, entry} = Brando.Blueprint.EntryQuery.get(schema, entry_id)
        Drafts.Params.snapshot(entry)
      end

    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    identity = Drafts.identity(schema, entry_id, user.id)
    %{drafts: drafts, copies: copies} = Drafts.offers(identity)

    counts =
      Map.new(
        [
          images: Brando.Images.Image,
          files: Brando.Files.File,
          videos: Brando.Videos.Video,
          galleries: Brando.Galleries.Gallery
        ],
        fn {key, schema} -> {key, Repo.aggregate(schema, :count)} end
      )

    json(conn, %{
      entry: entry,
      drafts:
        for draft <- drafts do
          edits = for edit <- draft.edits, do: %{address: edit.address, value: edit.value}
          %{id: draft.id, edits: edits}
        end,
      copies: length(copies),
      counts: counts
    })
  end

  def drafts(conn, %{"action" => "legacy-copies", "entry_id" => id}) do
    import Ecto.Query, only: [from: 2]
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    {:ok, entry} = Brando.Blueprint.EntryQuery.get(Pages.Page, String.to_integer(id))
    payload = whole_copy(entry, %{}, user)

    # Reproduce the legacy data from A-Form: mounting fills owners, positional
    # sequences and default gallery overrides, without an editorial change.
    block_ids = Enum.map(entry.entry_blocks, & &1.block.id)

    Repo.update_all(from(v in Brando.Content.Var, where: v.block_id in ^block_ids),
      set: [creator_id: nil, sequence: 0]
    )

    for row <- entry.entry_blocks, ref <- row.block.refs, ref.data.type == "gallery" do
      data = %{ref.data | data: %{ref.data.data | gallery_object_overrides: []}}
      ref |> Ecto.Changeset.change(data: data) |> Repo.update!()
    end

    for _ <- 1..14, do: write_copy(entry, payload, user)

    json(conn, %{ok: true})
  end

  # Whole copies of a new page, a minute apart, as an earlier release wrote them
  def drafts(conn, %{"action" => "history"}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))

    for index <- 1..10 do
      params = %{"title" => "Autumn campaign #{index}", "uri" => "autumn-campaign"}
      copy = write_copy(%Pages.Page{}, whole_copy(%Pages.Page{}, params, user), user)
      at = DateTime.add(copy.updated_at, -index * 60, :second)
      copy |> Ecto.Changeset.change(updated_at: at) |> Repo.update!()
    end

    json(conn, %{ok: true})
  end

  # A saved page of `count` headings, each with its number
  def drafts(conn, %{"action" => "long-page", "count" => count}) do
    [beam | _] = Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    header = Enum.find(Repo.all(Brando.Content.Module), &(&1.name["en"] == "Styled Header"))

    {:ok, page} =
      Pages.create_page(
        %{title: "Long page", uri: "long-page", language: "en", status: "draft"},
        user
      )

    blocks =
      for n <- 1..count,
          do: Brando.Content.Seed.block(header, user, refs: %{"h1" => %{text: "Heading #{n}"}})

    {:ok, page} = Brando.Content.Seed.add_blocks(page, blocks, user)
    json(conn, %{id: page.id})
  end

  # What a release before 0.55 kept of a page's form
  defp whole_copy(page, params, user) do
    blueprint = Pages.Page.__form__(:default)
    blocks = if page.id, do: Drafts.Params.snapshot(page.entry_blocks), else: []
    changeset = Pages.Page.changeset(page, params, user)

    %{
      "main" =>
        BrandoAdmin.Components.Form.Drafts.main_params(Pages.Page, blueprint, changeset),
      "blocks" => %{"blocks" => blocks},
      "transformers" => %{},
      "modules" => Drafts.Modules.manifest(%{"blocks" => blocks})
    }
  end

  defp write_copy(page, payload, user) do
    identity = Drafts.identity(Pages.Page, page.id, user.id)
    version = Brando.Blueprint.Snapshot.get_current_version(Pages.Page)
    fingerprint = Drafts.fingerprint(page)

    {:ok, copy} =
      Drafts.write(identity, Ecto.UUID.generate(), 1, payload, fingerprint, version)

    copy
  end

  def login_user(conn, user) do
    token = Users.generate_user_session_token(user)

    conn
    |> Conn.fetch_session()
    |> Conn.put_session(:user_token, token)
    |> Conn.put_session(:live_socket_id, "users_sessions:#{Base.url_encode64(token)}")
  end
end
