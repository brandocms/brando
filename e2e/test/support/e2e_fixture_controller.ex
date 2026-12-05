defmodule E2EFixtureController do
  use E2eProjectWeb, :controller

  alias E2E.MultiSiteHosts

  def login(conn, %{"email" => email}) do
    user = Brando.Users.get_user!(%{matches: %{email: email}})

    conn
    |> login_user(user)
    |> send_resp(200, "")
  end

  def setup(conn, %{"name" => scenario_name}) do
    # Extract the metadata from the user agent
    case Plug.Conn.get_req_header(conn, "user-agent") do
      [beam | _] ->
        # Allow this process to use the associated transaction
        Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    end

    # The multi-site-hosts-unwritable fixture leaves the served hosts file's folder read-only
    MultiSiteHosts.restore_file_dir()

    # Build the scenario
    scenario =
      case scenario_name do
        "admin-user" ->
          get_admin_user()

        "norwegian-admin-user" ->
          create_norwegian_admin_user()

        "single-datasource-modules" ->
          create_single_datasource_modules()

        "dated-meta-page" ->
          create_dated_meta_page()

        "template-video-page" ->
          create_template_video_page()

        "captioned-video-page" ->
          create_captioned_video_page()

        # The E2E admin itself in Norwegian, so it still sees what it owns
        # (assistant proposals, drafts). Rolled back with the sandbox.
        "admin-language-no" ->
          get_admin_user()
          |> Ecto.Changeset.change(language: :no)
          |> Brando.Repo.update!()

        "revision-panel" ->
          create_revision_panel()

        # The Index page linked to a Norwegian page, which is linked to
        # another English one: the Index page's Languages drawer lists that
        # one as linked through Norwegian
        "language-set" ->
          create_language_set()

        # A page with three rich-text variables (rich-text-rows.spec.js)
        "rich-text-vars-page" ->
          create_rich_text_vars_page()

        # Utilities → Loose blocks: three block trees no entry links to
        "loose-blocks" ->
          create_loose_blocks()

        # The dashboard after a database copied from another host started
        # here: two webhooks and a notification route paused
        # (`Brando.Crypto.Marker`)
        "database-moved" ->
          create_database_moved()

        # A database another encryption secret wrote: a user whose
        # two-factor secret and a webhook whose secret do not decrypt
        "encrypted-foreign" ->
          create_encrypted_foreign()

        # Utilities → Image sizes partway through a run the E2E admin started:
        # images waiting, and its work at 12 of 65. The work is in the
        # registry's memory, not the sandbox, so it gives up after a minute.
        "image-sizes-running" ->
          create_image_sizes_run()

        # A run whose images are done, rendering the pages that show them;
        # then the run done, and one with a page it could not render
        "image-sizes-pages" ->
          create_image_sizes_pages()

        "image-sizes-pages-done" ->
          end_image_sizes_run(0)

        "image-sizes-pages-failed" ->
          end_image_sizes_run(1)

        # An image Utilities → Image sizes recreates (the seeds have none)
        "image-sizes-image" ->
          create_image_sizes_image()
          get_admin_user()

        # And one it cannot recreate (no image type)
        "image-sizes-broken-image" ->
          create_image_sizes_image()

          Brando.Repo.insert!(%Brando.Images.Image{
            path: "images/site/default/broken.unknown",
            config_target: "default",
            width: 100,
            height: 100,
            status: :processed
          })

          get_admin_user()

        "media-upload" ->
          create_media_upload_module()

        # A module with an HTML ref whose template takes a parameter. The
        # editor variant signs in as an editor (the E2E admin with the
        # editor role, rolled back with the sandbox).
        "html-ref" ->
          create_html_ref_module()

        "html-ref-editor" ->
          create_html_ref_module()
          get_admin_user() |> Ecto.Changeset.change(role: :editor) |> Brando.Repo.update!()

        "content-transfer" ->
          create_content_transfer()

        "content-transfer-media" ->
          create_content_transfer_media()

        # Images → Alt text with a suggestion for each kind of context
        "alt-text-context" ->
          create_alt_text_context()

        "gallery-repeated-image" ->
          create_repeated_gallery_page()

        "gallery-video-playback" ->
          create_gallery_video_page()

        # A page with a container block whose palette gives two colours the
        # same hex value (#4085)
        "palette-repeated-hex" ->
          create_palette_repeated_hex_page()

        "gallery-preview" ->
          {_filename, image} = create_directory_avatar()
          [gallery | _] = Brando.Repo.all(Brando.Galleries.Gallery)

          Brando.Repo.insert!(%Brando.Galleries.GalleryObject{
            gallery_id: gallery.id,
            image_id: image.id,
            sequence: 0
          })

          get_admin_user()

        # An image whose file is in the media folder, so checks that look
        # for the media find it. Stays signed in as the Norwegian admin when
        # a spec has made one.
        "image-file" ->
          create_directory_avatar()

          Brando.Repo.get_by(Brando.Users.User, email: "norwegian-admin@brandocms.com") ||
            get_admin_user()

        "site-form" ->
          create_site_form()

        "frontend-edit" ->
          create_frontend_edit_page()

        "frontend-edit-planted" ->
          plant_frontend_edit_lookalikes()

        "mcp-proposals" ->
          create_mcp_proposals()

        # A proposal from a connected tool creating the English version of a
        # Norwegian synchronized article
        "mcp-create-translation" ->
          create_mcp_translation_proposal()

        # A proposal from a connected tool translating the English version of
        # a Norwegian synchronized article: the title translated, the subtitle
        # kept as it is, read and answered with the tools as a client would
        "mcp-translate" ->
          create_mcp_translate_proposal()

        "assistant-block-swap" ->
          create_block_swap_proposal()

        # A proposal from a connected tool creating a page whose share
        # image is a large portrait with its sizes on disk: its card shows
        # the image as its cover.
        "assistant-cover" ->
          create_cover_proposal()

        # Connected AI tools: the guidance for building from Figma, saved
        # twice, so the editor and its history show
        "mcp-figma-guidance" ->
          create_figma_guidance()

        # Connected AI tools → Figma connected through the site's app, with a
        # pasted token beside it: the app saved, connected, or needing a
        # reconnect. The E2E server never reaches Figma.
        "mcp-figma-app" ->
          create_figma_app(nil)

        "mcp-figma-connected" ->
          create_figma_app(:connected)

        "mcp-figma-needs-reconnect" ->
          create_figma_app(:needs_reconnect)

        # A connection of the E2E admin to Claude, and its calls, made
        # through the endpoint's tools as a client's would be: what its live
        # page (Security → Connected apps → Follow live) shows. Figma is out
        # of reach, so its import is the Activity event the tool would write.
        # "mcp-watch-empty" is the connection alone.
        "mcp-watch" ->
          create_mcp_watch(true)

        "mcp-watch-empty" ->
          create_mcp_watch(false)

        # The connection alone, set to apply unpublished translations
        # without review (Configuration → Integrations → Connected AI tools)
        "mcp-auto-apply" ->
          user = create_mcp_watch(false)
          [grant | _] = Brando.MCP.list_user_grants(user)
          :ok = Brando.MCP.set_auto_apply(grant.id, "unpublished_translations", user)
          user

        # Assistant → From connected tools, open while a tool works: the
        # connection with one proposal stored through the endpoint's tools,
        # then ("-next") the tool's newer version of it and a proposal about
        # another page
        "mcp-live-review" ->
          create_mcp_live_review()

        "mcp-live-review-next" ->
          continue_mcp_live_review()

        # A proposal from a connected tool, waiting for review, that replaces
        # the file of the Index page's share image (also two projects'
        # listing image) with a better copy of the same proportions; the
        # "-wide" one with a copy cut wider
        "mcp-image-replacement" ->
          create_image_replacement_proposal({2400, 1800})

        "mcp-image-replacement-wide" ->
          create_image_replacement_proposal({2400, 1350})

        "mcp-unloadable-proposal" ->
          create_unloadable_mcp_proposal()

        "assistant-applied-copy" ->
          create_applied_copy_proposal()

        "activity-actors" ->
          create_activity_actors()

        "notification-route-paused" ->
          create_paused_notification_route()

        # Screenshots only: a release whose definitions differ from the
        # seeded modules, planned into this node's release status. That is
        # kept per node, not per sandbox, so other tests on the server see it
        # until a fixture plans again; the suite doesn't use it.
        "release-module-changes" ->
          create_release_module_changes()

        # Block modules → Release changes: the release updates the Example
        # module's template (the Index page uses it), changes a module edited
        # here since (a conflict), and one never applied from files
        "release-review" ->
          create_release_review()

        # Screenshots only: a release that changes a palette's colour, adds a
        # palette and points a container at it with a new template
        "release-styles" ->
          create_release_styles()

        # A release that removes the Single Image with Caption module's
        # `show_border` var, which one of its blocks holds a value for
        "release-removal" ->
          create_release_removal()

        # The same, renaming the var (`renamed_from`): the apply moves the
        # block's value
        "release-rename" ->
          create_release_removal(:rename)

        # The removal, with the block on a published page (/release-drop)
        # whose template still reads the var: the apply can drop the value,
        # and Revert puts it back
        "release-drop" ->
          create_release_removal(:drop)

        # Screenshots only: the same, with more blocks holding the old key
        # than an apply moves, so the apply leaves them for resolve --map
        "release-rename-over-limit" ->
          user = create_release_removal(:rename)
          module = Brando.Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
          bare_blocks!(module, "show_border", 1500, user)
          user

        # Screenshots only: the same, with the module edited here since its
        # last apply, so the rename is in a conflict
        "release-rename-conflict" ->
          user = create_release_removal(:rename)
          module = Brando.Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
          module |> Ecto.Changeset.change(class: "edited-here") |> Brando.Repo.update!()
          Brando.Activity.record(:updated, module, user, fields: ["class"])
          user

        # Screenshots only: the same, with the block holding a value of its
        # own under the new key, so the move is refused
        "release-rename-conflict-refused" ->
          user = create_release_removal(:rename)
          module = Brando.Repo.get_by!(Brando.Content.Module, class: "single-image-caption")
          module |> Ecto.Changeset.change(class: "edited-here") |> Brando.Repo.update!()
          Brando.Activity.record(:updated, module, user, fields: ["class"])
          # The block create_release_removal/1 added, the module's newest
          block =
            Brando.Content.Block
            |> Brando.Repo.all()
            |> Enum.filter(&(&1.module_id == module.id))
            |> Enum.max_by(& &1.id)

          Brando.Repo.insert!(%Brando.Content.Var{
            block_id: block.id,
            key: "framed",
            type: :boolean,
            label: %{"en" => "Framed"},
            value_boolean: true
          })

          user

        # Write with AI in the text blocks of the Index page's module
        # (Example module), which a module turns on in the module editor
        "write-with-ai-module" ->
          user = get_admin_user()
          module = Brando.Repo.get_by!(Brando.Content.Module, class: "example")
          {:ok, _} = Brando.Content.update_module(module, %{write_with_ai: true}, user)
          user

        "markdown-source" ->
          E2E.MarkdownProvider.setup(get_admin_user())

        "markdown-source-third" ->
          E2E.MarkdownProvider.advance(get_admin_user(), "c", "Third")

        "markdown-source-fourth" ->
          E2E.MarkdownProvider.advance(get_admin_user(), "d", "Fourth")

        "video-library-folders" ->
          create_video_library_folders()

        # Two sites with hosts in every served-hosts state, on a server
        # started with BRANDO_E2E_MULTI_SITE=1 (MultiSiteHosts)
        "multi-site-hosts" ->
          MultiSiteHosts.setup(get_admin_user())

        "multi-site-hosts-site-admin" ->
          MultiSiteHosts.setup(get_admin_user(), site_admin: true)

        "multi-site-hosts-unwritable" ->
          MultiSiteHosts.setup(get_admin_user(), unwritable: true)

        "multi-site-static" ->
          MultiSiteHosts.setup(get_admin_user(), static: true)

        "multi-site-rsync" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: true)

        "multi-site-rsync-review" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: :review)

        "multi-site-rsync-unknown" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: :unknown)

        "multi-site-rsync-choice" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: :choice)

        "multi-site-rsync-site-admin" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: true, site_admin: true)

        "multi-site-rsync-publisher" ->
          MultiSiteHosts.setup(get_admin_user(), rsync: :unknown, publisher: true)

        "multi-site-deploy-targets" ->
          MultiSiteHosts.setup(get_admin_user(), deploy_targets: true)

        "multi-site-static-builds" ->
          MultiSiteHosts.setup(get_admin_user(), static: true, every_state: true)

        "multi-site-static-published" ->
          MultiSiteHosts.setup(get_admin_user(), published: true)

        "multi-site-publish-" <> state when state in ~w(changes ready failed publishing) ->
          MultiSiteHosts.setup(get_admin_user(),
            published: true,
            publish: String.to_existing_atom(state)
          )

        "multi-site-static-no-preview-host" ->
          MultiSiteHosts.setup(get_admin_user(), published: true, no_preview_host: true)

        "multi-site-queued" ->
          MultiSiteHosts.setup(get_admin_user(), queued: true)

        "multi-site-many" ->
          MultiSiteHosts.setup(get_admin_user(), many_sites: true)

        "multi-site-usage" ->
          MultiSiteHosts.setup(get_admin_user(), usage: true)

        # An installation upgraded before the usage table's migration ran;
        # the sandbox rolls the drop back
        "multi-site-usage-no-table" ->
          scenario = MultiSiteHosts.setup(get_admin_user())
          E2eProject.Repo.query!("DROP TABLE public.sites_usage_days")
          scenario
      end

    # Log the user in
    conn = login_user(conn, scenario)

    send_resp(conn, 200, "")
  end

  # Three seeded modules: one the release changes, one changed here since the
  # release's version was applied, one changed on both sides
  defp create_release_module_changes do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    dir = Path.join(System.tmp_dir!(), "brando-e2e-release-#{System.unique_integer([:positive])}")
    {:ok, _} = Brando.Content.Definitions.export(dir, user)
    opts = [path: dir, version: "2026.11.17-1"]
    # Records every module as applied: the database equals the files
    {:ok, _} = Brando.Content.Definitions.Release.plan(opts)

    [release, admin, both] =
      from(m in Brando.Content.Module,
        where: is_nil(m.parent_id) and is_nil(m.deleted_at) and is_nil(m.source_module_id),
        order_by: [asc: m.sequence, asc: m.id],
        limit: 3
      )
      |> Brando.Repo.all()

    edit_release_class!(dir, release)

    for module <- [admin, both],
        do: module |> Ecto.Changeset.change(class: "edited-here") |> Brando.Repo.update!()

    edit_release_class!(dir, both)

    # :unchanged when an earlier shot planned the same state
    status = Brando.Content.Definitions.ReleaseStatus.refresh(nil, opts)
    true = status in [:planned, :unchanged]
    File.rm_rf!(dir)
    user
  end

  defp create_release_review do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    dir = Brando.Content.Definitions.Release.path()
    File.rm_rf!(dir)
    {:ok, _} = Brando.Content.Definitions.export(dir, user)
    File.rm(Path.join(dir, "modules.lock.json"))
    {:ok, _} = Brando.Content.Definitions.Release.plan(version: "2026.11.16-1")

    example = Brando.Repo.get_by!(Brando.Content.Module, class: "example")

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
      |> Brando.Repo.all()

    conflict |> Ecto.Changeset.change(class: "edited-here") |> Brando.Repo.update!()
    Brando.Activity.record(:updated, conflict, user, fields: ["class"])
    edit_release_class!(dir, conflict)

    never |> Ecto.Changeset.change(class: "made-here") |> Brando.Repo.update!()
    Brando.Repo.delete_all(from(a in Brando.Content.DefinitionApply, where: a.uid == ^never.uid))
    user
  end

  # `count` blocks of `module` in no entry, each holding the boolean `key`
  defp bare_blocks!(module, key, count, user) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    blocks =
      for _ <- 1..count,
          do: %{
            uid: Brando.Utils.generate_uid(),
            type: :module,
            module_id: module.id,
            module_origin: :local,
            creator_id: user.id,
            inserted_at: now,
            updated_at: now
          }

    {_, inserted} = Brando.Repo.insert_all(Brando.Content.Block, blocks, returning: [:id])

    Brando.Repo.insert_all(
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

  defp create_release_removal(change \\ :remove) do
    user = get_admin_user()
    dir = Brando.Content.Definitions.Release.path()
    File.rm_rf!(dir)
    {:ok, _} = Brando.Content.Definitions.export(dir, user)
    File.rm(Path.join(dir, "modules.lock.json"))
    {:ok, _} = Brando.Content.Definitions.Release.plan(version: "2026.11.22-1")

    module = Brando.Repo.get_by!(Brando.Content.Module, class: "single-image-caption")

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        uid: Brando.Utils.generate_uid(),
        type: :module,
        module_id: module.id,
        creator_id: user.id
      })

    Brando.Repo.insert!(%Brando.Content.Var{
      block_id: block.id,
      key: "show_border",
      type: :boolean,
      label: %{"en" => "Show border"},
      value_boolean: true
    })

    file = release_file!(dir, module)
    source = File.read!(file)

    edited =
      case change do
        removal when removal in [:remove, :drop] ->
          Regex.replace(~r/\n    var "show_border", "boolean" do\n.*?\n    end\n/s, source, "\n")

        :rename ->
          String.replace(
            source,
            ~s(var "show_border", "boolean" do\n),
            ~s(var "framed", "boolean" do\n      renamed_from "show_border"\n)
          )
      end

    File.write!(file, edited)

    case change do
      :rename -> publish_renamed_block!(dir, module, block, user)
      :drop -> publish_block!(module, block, user, "Release drop", "release-drop")
      :remove -> :ok
    end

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
  defp publish_block!(module, block, user, title, uri) do
    import Ecto.Query, only: [from: 2]

    Brando.Repo.update_all(
      from(b in Brando.Content.Block, where: b.id == ^block.id),
      set: [source: Brando.Pages.Page.Blocks]
    )

    Brando.Content.Blocks.sync_blocks([block.id], module.id)

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: title,
        uri: uri,
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
  end

  defp create_release_styles do
    user = get_admin_user()
    dir = Brando.Content.Definitions.Release.path()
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

    {:ok, bundle} = Brando.Content.Definitions.read(dir)
    {:ok, plan} = Brando.Content.Definitions.plan(bundle, user)
    {:ok, _} = Brando.Content.Definitions.apply(plan, user)
    {:ok, _} = Brando.Content.Definitions.Release.plan(version: "2026.11.23-1")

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
      Brando.Repo.insert!(%Brando.Videos.Video{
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

  defp create_single_datasource_modules do
    for {type, label, code} <- [
          {:liquid, "Liquid",
           "<div class=\"single-project\">{% for entry in entries %}{{ entry.title }}{% endfor %}</div>"},
          {:heex, "HEEx", "<div class=\"single-project\"><span :for={entry <- @entries}>{entry.title}</span></div>"}
        ] do
      Brando.Repo.insert!(%Brando.Content.Module{
        uid: Brando.Utils.generate_uid(),
        type: type,
        name: %{"en" => "One project (#{label})", "no" => "Ett prosjekt (#{label})"},
        namespace: %{"en" => "03 DATASOURCE", "no" => "03 DATAKILDE"},
        class: "single-project-#{type}",
        code: code,
        datasource: true,
        datasource_module: "Elixir.E2eProject.Projects.Project",
        datasource_type: :single,
        datasource_query: "one_project"
      })
    end

    get_admin_user()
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
      Brando.Repo.get_by!(Brando.Content.Identifier, schema: E2eProject.Projects.Project, entry_id: alpha.id)

    module =
      Brando.Repo.insert!(%Brando.Content.Module{
        uid: Brando.Utils.generate_uid(),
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
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Dated projects",
        uri: "dated-projects",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Brando.Pages.Page.Blocks),
      "block_identifiers" => [%{"identifier_id" => identifier.id, "sequence" => 0}],
      "identifier_metas" => %{
        "#{inspect(E2eProject.Projects.Project)}_#{alpha.id}" => %{"day" => nil, "starts_at" => "2026-12-01"}
      }
    }

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
    user
  end

  # A Slack notification route posting to the E2E receiver, paused after its
  # last message failed for good, with that message in its delivery log.
  defp create_paused_notification_route do
    user = get_admin_user()

    url =
      String.trim_trailing(E2eProjectWeb.Endpoint.url(), "/") <>
        "/e2e/webhook-receiver/notification-route-paused"

    routing = Brando.Notifications.Routing

    {:ok, route} =
      routing.create_route(
        %{
          "name" => "Editors' channel",
          "kind" => "slack",
          "url" => url,
          "events" => ["scheduled_publish", "failed_job"]
        },
        user
      )

    Brando.Repo.insert!(%Brando.Notifications.Delivery{
      route_id: route.id,
      event: "failed_job",
      notification: %{
        "event" => "failed_job",
        "site" => "e2e",
        "job" => %{
          "worker" => "E2eProject.Worker.Sync",
          "attempt" => 10,
          "max_attempts" => 10,
          "error" => "timeout"
        }
      },
      state: "failed",
      response_status: 500,
      error: nil,
      attempts: 10,
      duration_ms: 120,
      completed_at: DateTime.utc_now()
    })

    {:ok, _route} = routing.pause(route, :failures, :system)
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
      Brando.Repo.insert!(%Brando.Content.Module{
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
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Contact",
        uri: "contact-us",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Brando.Pages.Page.Blocks),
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
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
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
      Brando.Repo.insert!(%Brando.Content.Module{
        uid: Ecto.UUID.generate(),
        type: :liquid,
        name: %{"en" => "Template video", "no" => "Malvideo"},
        class: "template-video",
        namespace: %{"en" => "Content"},
        help_text: %{},
        code: ~s(<div class="template-video">{% video "#{Brando.Utils.media_url(file)}" %}</div>)
      })

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        type: :module,
        module_id: module.id,
        uid: Brando.Utils.generate_uid(),
        creator_id: user.id
      })

    publish_block!(module, block, user, "Template video", "template-video")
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
      Brando.Repo.insert!(%Brando.Videos.Video{
        type: :external_file,
        source_url: Brando.Utils.media_url(file),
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
            %{name: "clip", uid: Brando.Utils.generate_uid(), data: %{type: "video", data: %{}}}
          ]
        },
        user
      )

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "refs" => [
            %{
              "uid" => Brando.Utils.generate_uid(),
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
      |> Brando.Repo.insert!()

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Captioned video",
        uri: "captioned-video",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
    user
  end

  # A published page for frontend edit mode (`/frontend-edit`): a headline
  # block, a container holding a text block, and an embedded shared fragment.
  # Rendered as a save would, so the page serves stored block HTML.
  defp create_frontend_edit_page do
    import Ecto.Query, only: [from: 2]
    user = get_admin_user()

    module =
      Brando.Repo.insert!(%Brando.Content.Module{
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
            uid: Brando.Utils.generate_uid(),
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
        "uid" => Brando.Utils.generate_uid(),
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
            "uid" => Brando.Utils.generate_uid(),
            "name" => "body",
            "data" => %{"type" => "text", "data" => %{"text" => "<p>Body of #{headline}</p>"}}
          }
        ]
      }

      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(params, user)
      |> Brando.Repo.insert!()
    end

    insert_block = fn params ->
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        Map.merge(%{"uid" => Brando.Utils.generate_uid(), "creator_id" => user.id}, params),
        user
      )
      |> Brando.Repo.insert!()
    end

    fragment =
      Brando.Repo.insert!(%Brando.Pages.Fragment{
        title: "Shared notice",
        parent_key: "frontend-edit",
        key: "notice",
        language: :en,
        status: :published,
        creator_id: user.id
      })

    fragment_text = block.(Brando.Pages.Fragment.Blocks, "Shared notice text", nil)

    Brando.Repo.insert!(
      struct(Brando.Pages.Fragment.Blocks, %{
        entry_id: fragment.id,
        block_id: fragment_text.id,
        sequence: 0
      })
    )

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Fragment, fragment.id)

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Frontend edit",
        uri: "frontend-edit",
        language: :en,
        status: :published,
        template: "frontend_edit.html",
        creator_id: user.id
      })

    source = Brando.Pages.Page.Blocks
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
      Brando.Repo.insert!(%Brando.Content.Module{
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
    featured_module = Brando.Repo.get_by!(Brando.Content.Module, class: "featured-projects")

    featured =
      insert_block.(%{
        "type" => "module",
        "module_id" => featured_module.id,
        "source" => to_string(source)
      })

    alpha = Brando.Repo.get_by!(E2eProject.Projects.Project, slug: "test-project-alpha")

    alpha_identifier =
      Brando.Repo.one!(
        from i in Brando.Content.Identifier,
          where: i.entry_id == ^alpha.id and i.schema == ^to_string(E2eProject.Projects.Project)
      )

    Brando.Repo.insert!(%Brando.Content.BlockIdentifier{
      block_id: featured.id,
      identifier_id: alpha_identifier.id,
      sequence: 0
    })

    # A picture block without an image yet, from the seeded live preview module.
    picture_module =
      Brando.Repo.get_by!(Brando.Content.Module,
        name: %{"en" => "Single Image with Caption", "no" => "Enkelt bilde med bildetekst"}
      )

    picture =
      picture_module.id
      |> Brando.Content.Blocks.build_module_block(user.id, nil, source, :module)
      |> Brando.Repo.insert!()
      |> Brando.Repo.preload(:vars)

    for %{key: "caption"} = var <- picture.vars do
      var |> Ecto.Changeset.change(value: "A picture caption") |> Brando.Repo.update!()
    end

    [intro, container, embed, picture, title_block, featured]
    |> Enum.with_index()
    |> Enum.each(fn {root, sequence} ->
      Brando.Repo.insert!(struct(source, %{entry_id: page.id, block_id: root.id, sequence: sequence}))
    end)

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

    # A project whose template marks its title, introduction and listing
    # image as editable fields (`project_html/detail.html.heex`).
    {_filename, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(focal: %Brando.Images.Focal{x: 50, y: 50})
      |> Brando.Repo.update!()

    client =
      Brando.Repo.insert!(%E2eProject.Projects.Client{name: "Alpha client", slug: "alpha-client"})

    E2eProject.Projects.Project
    |> Brando.Repo.get_by!(slug: "test-project-alpha")
    |> Ecto.Changeset.change(
      introduction: "<p>An introduction to Alpha.</p>",
      listing_image_id: image.id,
      client_id: client.id
    )
    |> Brando.Repo.update!()

    user
  end

  # What someone who can only write rich text can do to the `frontend-edit`
  # page: look-alikes of the overlay's configuration in the first block's text,
  # saved through the block changeset, so the sanitizer has passed them. Their
  # manifest lists that block, and their editor address sets the page's title.
  defp plant_frontend_edit_lookalikes do
    import Ecto.Query, only: [from: 2]
    user = get_admin_user()
    page = Brando.Repo.get_by!(Brando.Pages.Page, uri: "frontend-edit")

    block =
      Brando.Repo.one!(
        from b in Brando.Content.Block,
          join: j in Brando.Pages.Page.Blocks,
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
    |> Brando.Repo.update!()

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)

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
        Brando.Pages.create_page(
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
    {:ok, _} = Brando.Pages.update_page(hotel.id, %{meta_description: "By the sea"}, user)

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
      {:ok, _} = Brando.Pages.update_page(hotel.id, %{status: :published}, user)
    end)

    gone = page.("Old lobby", "activity-old-lobby")
    Brando.Repo.delete!(gone)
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
        Brando.Pages.create_page(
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

  defp create_mcp_translation_proposal do
    user = get_admin_user()
    alias Brando.Content.Proposals.Tools

    {:ok, source} =
      E2eProject.SyncTest.create_article(
        %{
          title: "Fjordhuset",
          slug: "fjordhuset",
          language: "no",
          status: "published",
          year: 2020
        },
        user
      )

    op = %{
      "op" => "create_translation",
      "source" => %{"content_type" => "E2eProject.SyncTest.Article", "id" => source.id},
      "language" => "en",
      "ref" => "english"
    }

    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    {:ok, %{applicable: true}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Create the English version", "operations" => [op]},
        context
      )

    user
  end

  defp create_mcp_translate_proposal do
    user = get_admin_user()
    alias Brando.Content.Proposals.Tools

    {:ok, source} =
      E2eProject.SyncTest.create_article(
        %{
          title: "Fjordhuset",
          subtitle: "Arkitektkontor",
          slug: "fjordhuset-oversatt",
          language: "no",
          status: "published",
          year: 2020
        },
        user
      )

    {:ok, target} =
      Brando.Translations.create_target(E2eProject.SyncTest.Article, source.id, :en, user)

    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    {:ok, work} =
      Tools.call(
        "translation_work",
        %{"content_type" => "E2eProject.SyncTest.Article", "id" => target.id},
        context
      )

    op = %{
      "op" => "translate",
      "target" => %{"content_type" => "E2eProject.SyncTest.Article", "id" => target.id},
      "source_digest" => work.source_digest,
      "texts" => %{"title" => "The Fjord House"},
      "reviewed" => ["subtitle"]
    }

    {:ok, %{applicable: true}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Translate into English", "operations" => [op]},
        context
      )

    user
  end

  defp create_mcp_watch(calls?) do
    user = get_admin_user()
    tenant = Brando.MCP.tenant(nil, nil)
    :ok = Brando.MCP.set_enabled(tenant, true, user)

    grant =
      Brando.Repo.insert!(%Brando.MCP.Grant{
        user_id: user.id,
        resource: Brando.MCP.resource(tenant),
        client_id: "https://claude.ai/oauth/mcp-oauth-client-metadata",
        client_name: "Claude",
        redirect_uri: "https://claude.ai/api/mcp/auth_callback",
        scope: "content"
      })

    if calls?, do: mcp_watch_calls(grant, user, tenant)
    user
  end

  defp mcp_watch_calls(grant, user, tenant) do
    auth = %{grant: grant, user: user, token: %{id: nil}}
    call = &Brando.MCP.Tools.call(&1, &2, auth, tenant)
    page = Brando.Repo.get_by!(Brando.Pages.Page, uri: "index", language: "en")

    call.("brando_content_list_content_types", %{})
    call.("brando_content_describe_content_type", %{"content_type" => "Brando.Pages.Page"})

    call.("brando_content_search_entries", %{
      "query" => "Index",
      "content_type" => "Brando.Pages.Page"
    })

    call.("brando_content_entry_outline", %{
      "content_type" => "Brando.Pages.Page",
      "id" => page.id
    })

    call.("brando_content_describe_module", %{"module" => "local:0"})

    images = for _ <- 1..4, do: create_sized_portrait().id

    Brando.Activity.tool_called(grant, user, "brando_figma_import_images",
      duration_ms: 3_120,
      summary: %{
        "input" => %{},
        "output" => %{"frame" => "Case – Tipping", "images" => 4},
        "folder" => "figma/case-tipping",
        "images" =>
          images
          |> Enum.with_index()
          |> Enum.map(fn {id, i} -> %{"id" => id, "reused" => i == 3} end)
      }
    )

    call.("brando_content_prepare_proposal", %{
      "summary" => "Retitle the Index page for the spring campaign",
      "operations" => [
        %{
          "op" => "set_fields",
          "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
          "fields" => %{"title" => "Spring at the studio"}
        }
      ]
    })
  end

  defp create_mcp_live_review do
    user = create_mcp_watch(false)
    page = Brando.Repo.get_by!(Brando.Pages.Page, uri: "index", language: "en")
    mcp_live_retitle(user, page, "Retitle the Index page", "Spring at the studio")
    user
  end

  defp continue_mcp_live_review do
    user = get_admin_user()
    index = Brando.Repo.get_by!(Brando.Pages.Page, uri: "index", language: "en")

    {:ok, other} =
      Brando.Pages.create_page(
        %{title: "Visit", uri: "visit", language: "en", template: "default.html", status: :draft},
        user
      )

    mcp_live_retitle(user, index, "Retitle the Index page, shorter", "Spring")
    mcp_live_retitle(user, other, "Retitle the Visit page", "Visit the studio")
    user
  end

  defp mcp_live_retitle(user, page, summary, title) do
    tenant = Brando.MCP.tenant(nil, nil)
    grant = Brando.Repo.get_by!(Brando.MCP.Grant, user_id: user.id, client_name: "Claude")
    auth = %{grant: grant, user: user, token: %{id: nil}}

    Brando.MCP.Tools.call(
      "brando_content_prepare_proposal",
      %{
        "summary" => summary,
        "operations" => [
          %{
            "op" => "set_fields",
            "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
            "fields" => %{"title" => title}
          }
        ]
      },
      auth,
      tenant
    )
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

    index = Brando.Repo.get_by!(Brando.Pages.Page, uri: "index", language: "en")
    index |> Ecto.Changeset.change(meta_image_id: old.id) |> Brando.Repo.update!()

    for slug <- ["test-project-alpha", "test-project-beta"],
        project = Brando.Repo.get_by(E2eProject.Projects.Project, slug: slug),
        do: project |> Ecto.Changeset.change(listing_image_id: old.id) |> Brando.Repo.update!()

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

    Brando.Repo.insert!(%Brando.Images.Image{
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

    Brando.Repo.insert!(%Brando.Images.Image{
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
    module = Brando.Repo.get_by!(Brando.Content.Module, class: "example")
    index = Brando.Repo.get_by!(Brando.Pages.Page, uri: "index", language: "en")

    [%{block: %{uid: old}} | _] =
      Brando.Content.Transfer.Catalog.load!(Brando.Pages.Page, index.id, user).entry_blocks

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

  # A proposal from a connected tool as an earlier version stored it, before
  # the content type catalogue was checked: a page create whose content type
  # names a global set. Its review is refused; it can only be discarded.
  defp create_unloadable_mcp_proposal do
    alias Brando.Content.Proposals.{Record, Tools}

    user = get_admin_user()
    context = %Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}

    op = %{
      "op" => "create_entry",
      "content_type" => "Brando.Pages.Page",
      "ref" => "planted",
      "fields" => %{"title" => "Planted", "uri" => "mcp-planted", "language" => "en"}
    }

    {:ok, %{proposal_id: id}} =
      Tools.call(
        "prepare_proposal",
        %{"summary" => "Add a global set", "operations" => [op]},
        context
      )

    record = Brando.Repo.get!(Record, id)
    [stored] = record.operations
    fields = %{"label" => "Planted", "key" => "planted", "language" => "en"}

    record
    |> Ecto.Changeset.change(operations: [%{stored | "content_type" => "Brando.Sites.GlobalSet", "fields" => fields}])
    |> Brando.Repo.update!()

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
      Brando.Repo.one!(from(m in Brando.Content.Module, where: m.class == "team-section", limit: 1))

    member =
      Brando.Repo.one!(from(m in Brando.Content.Module, where: m.parent_id == ^section.id, limit: 1))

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
      Brando.Pages.create_page(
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

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: team.id, sequence: 0}))

    # The revision an undo goes back to holds the blocks too.
    {:ok, _} =
      Brando.Revisions.create_revision(
        Brando.Content.Transfer.Catalog.load!(Brando.Pages.Page, page.id, user),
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

    Brando.Repo.insert!(%Brando.Images.Image{
      path: relative_path,
      status: :processed,
      width: 292,
      height: 173,
      config_target: "default",
      formats: [:jpg],
      sizes: %{}
    })
  end

  defp create_image_sizes_run do
    import Ecto.Query, only: [from: 2]

    alias Brando.Images.SizeRun
    alias BrandoAdmin.Work

    user = get_admin_user()
    for _ <- 1..3, do: create_image_sizes_image()

    images =
      Brando.Repo.all(from(i in Brando.Images.Image, where: not is_nil(i.config_target), limit: 3))

    # Inserted as rows: the E2E server runs jobs inline when Oban inserts them
    for image <- images do
      %{
        image_id: image.id,
        config_target: image.config_target,
        user_id: user.id,
        field_full_path: [],
        silent: true
      }
      |> Brando.Tenant.Job.attach()
      |> Brando.Worker.ImageProcessor.new(meta: %{"image_size_run" => true})
      |> Brando.Repo.insert!()
    end

    SizeRun.begin(user)
    Work.start(user, SizeRun.work_key(), nil, total: 65, timeout: 60_000)
    Work.update(user, SizeRun.work_key(), nil, done: 12)
    user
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
    |> Brando.Repo.insert!()

    for entry_id <- 1..11 do
      %{schema: "Elixir.Brando.Pages.Page", entry_id: 100_000 + entry_id}
      |> Brando.Tenant.Job.attach()
      |> Brando.Worker.EntryRenderer.new(meta: %{"brando_runs" => [run]}, schedule_in: 60)
      |> Ecto.Changeset.delete_change(:unique)
      |> Brando.Repo.insert!()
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
    Brando.Repo.delete_all(from(j in Oban.Job, where: j.worker in ^workers))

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
      Brando.Repo.insert!(%Brando.Webhooks.Webhook{
        name: name,
        url: "https://hooks.example.com/#{name}",
        secret_ciphertext: "",
        active: false,
        paused_reason: :manual
      })
    end

    deploy = webhook.("Deploy hook")
    cache = webhook.("Cache purge")

    Brando.Repo.insert!(%Brando.Crypto.Marker{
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

    Brando.Repo.insert!(%Brando.Crypto.Marker{
      id: 1,
      value: foreign.("brando", "brando.crypto_marker"),
      host: "www.example.com"
    })

    user =
      Brando.Repo.insert!(%Brando.Users.User{
        name: "Lost Phone",
        email: "lost-phone@brandocms.com",
        password: Bcrypt.hash_pwd_salt("brandocms"),
        role: :editor,
        language: :en
      })

    Brando.Repo.insert!(%Brando.Users.Security{
      user_id: user.id,
      totp_secret: foreign.("JBSWY3DPEHPK3PXP", "users.totp_secret:#{user.id}"),
      totp_enabled_at: DateTime.truncate(DateTime.utc_now(), :second)
    })

    hook =
      Brando.Repo.insert!(%Brando.Webhooks.Webhook{
        name: "Deploy hook",
        url: "https://hooks.example.com/",
        secret_ciphertext: ""
      })

    Brando.Repo.update!(
      Ecto.Changeset.change(hook,
        secret_ciphertext: foreign.("whsec_secret", "webhooks.secret:#{hook.id}")
      )
    )

    get_admin_user()
  end

  defp create_loose_blocks do
    import Ecto.Query, only: [from: 2]

    user = get_admin_user()
    module = Brando.Repo.one!(from(m in Brando.Content.Module, order_by: m.id, limit: 1))
    for sequence <- 0..2, do: team_block!(user, module, nil, sequence, [])
    user
  end

  defp team_block!(user, module, parent_id, sequence, vars) do
    %Brando.Content.Block{}
    |> Brando.Content.Block.recursive_block_changeset(
      %{
        "uid" => Brando.Utils.generate_uid(),
        "type" => if(parent_id, do: "module_entry", else: "module"),
        "module_id" => module.id,
        "multi" => module.multi,
        "parent_id" => parent_id,
        "sequence" => sequence,
        "creator_id" => user.id,
        "source" => to_string(Brando.Pages.Page.Blocks),
        "vars" => vars
      },
      user
    )
    |> Brando.Repo.insert!()
  end

  defp create_norwegian_admin_user do
    user =
      Brando.Repo.insert!(%Brando.Users.User{
        name: "Norsk administrator",
        email: "norwegian-admin@brandocms.com",
        password: Bcrypt.hash_pwd_salt("brandocms"),
        role: :superuser,
        language: :no,
        config: %Brando.Users.UserConfig{content_language: :en}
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

  # A gallery block's video with Loop set On and Controls Off; the rest are
  # Default (#4020)
  defp create_gallery_video_page do
    video =
      Brando.Repo.insert!(%Brando.Videos.Video{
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

  defp create_palette_repeated_hex_page do
    user = get_admin_user()

    palette =
      Brando.Repo.insert!(%Brando.Content.Palette{
        uid: Brando.Utils.generate_uid(),
        name: "Repeated hex",
        key: "repeated_hex",
        namespace: "general",
        status: :published,
        creator_id: user.id,
        colors: [
          %Brando.Content.Palette.Color{key: "bg", name: "Background", hex_value: "#465238"},
          %Brando.Content.Palette.Color{key: "fg", name: "Text", hex_value: "#f8eece"},
          %Brando.Content.Palette.Color{key: "accent", name: "Accent", hex_value: "#f8eece"}
        ]
      })

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Repeated hex palette",
        uri: "repeated-hex-palette",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        uid: Brando.Utils.generate_uid(),
        type: :container,
        palette_id: palette.id,
        source: Brando.Pages.Page.Blocks,
        creator_id: user.id
      })

    Brando.Repo.insert!(%Brando.Pages.Page.Blocks{entry_id: page.id, block_id: block.id, sequence: 0})
    user
  end

  defp insert_gallery_page(title, uri, gallery_objects, overrides) do
    user = get_admin_user()
    module = Brando.Repo.get_by!(Brando.Content.Module, class: "gallery-controls")

    gallery =
      Brando.Repo.insert!(%Brando.Galleries.Gallery{
        config_target: "ref:gallery",
        gallery_objects: gallery_objects
      })

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: title,
        uri: uri,
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: user.id
      })

    block =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(
        %{
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "source" => to_string(Brando.Pages.Page.Blocks),
          "creator_id" => user.id,
          "refs" => [
            %{
              "uid" => Brando.Utils.generate_uid(),
              "name" => "gallery",
              "description" => "Image gallery",
              "gallery_id" => gallery.id,
              "data" => %{
                "type" => "gallery",
                "data" => %{"gallery_object_overrides" => overrides}
              }
            }
          ]
        },
        user
      )
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(%Brando.Pages.Page.Blocks{
      entry_id: page.id,
      block_id: block.id,
      sequence: 0
    })

    {:ok, _} = Brando.Content.Blocks.render_entry(Brando.Pages.Page, page.id)
    user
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
      Brando.Pages.create_page(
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
      Brando.Repo.insert!(%Brando.Pages.Page{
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
    :ok = Brando.Pages.Page.Alternate.add(1, norsk.id)
    :ok = Brando.Pages.Page.Alternate.add(norsk.id, english.id)
    user
  end

  defp create_revision_panel do
    user = create_norwegian_admin_user()
    {_filename, avatar} = create_directory_avatar()
    author = Brando.Repo.get!(Brando.Users.User, 1)

    author =
      author
      |> Ecto.Changeset.change(name: "Anne-Kristine Søndergaard", avatar_id: avatar.id)
      |> Brando.Repo.update!()

    page = Brando.Repo.get!(Brando.Pages.Page, 1)
    {:ok, _active} = Brando.Revisions.create_revision(page, author)
    {:ok, protected} = Brando.Revisions.create_revision(page, author, false)

    Brando.Revisions.protect_revision(
      Brando.Pages.Page,
      page.id,
      protected.revision,
      true,
      :system
    )

    {:ok, scheduled} = Brando.Revisions.create_revision(page, user, false)
    Brando.Revisions.mark_revision_scheduled(Brando.Pages.Page, page.id, scheduled.revision, true)
    {:ok, _inactive} = Brando.Revisions.create_revision(page, :system, false)
    user
  end

  defp create_content_transfer do
    user = get_admin_user()

    module =
      Brando.Repo.insert!(%Brando.Content.Module{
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
            uid: Brando.Utils.generate_uid(),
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
            Brando.Repo.insert!(%Brando.Pages.Page{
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

          Brando.Content.create_identifier(Brando.Pages.Page, page)
          page
        end
      )

    params = %{
      "uid" => Brando.Utils.generate_uid(),
      "type" => "module",
      "module_id" => module.id,
      "creator_id" => user.id,
      "source" => to_string(Brando.Pages.Page.Blocks),
      "description" => "Introduction",
      "refs" => [
        %{
          "uid" => Brando.Utils.generate_uid(),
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
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 0}))

    previous =
      params
      |> Map.put("uid", Brando.Utils.generate_uid())
      |> put_in(["refs", Access.at(0), "uid"], Brando.Utils.generate_uid())
      |> put_in(
        ["refs", Access.at(0), "data", "data", "text"],
        "<p>Discover the stories behind our previous collection.</p>"
      )

    previous =
      %Brando.Content.Block{}
      |> Brando.Content.Block.recursive_block_changeset(previous, user)
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(
      struct(Brando.Pages.Page.Blocks, %{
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
        uid: Brando.Utils.generate_uid(),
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
      page = Repo.get_by!(Brando.Pages.Page, uri: uri)
      join = Repo.get_by!(Brando.Pages.Page.Blocks, entry_id: page.id)

      for ref <- [
            picture.("cover", "Hero", cover, 1),
            picture.("detail", "Detail", detail_here, 2)
          ] do
        ref |> Map.put(:block_id, join.block_id) |> Repo.insert!()
      end

      story =
        Repo.insert!(%Content.Block{
          uid: Brando.Utils.generate_uid(),
          type: :module,
          module_id: module.id,
          creator_id: user.id,
          source: to_string(Brando.Pages.Page.Blocks),
          description: "The details",
          refs: [picture.("detail", "Detail", detail_below, 0)]
        })

      Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: story.id, sequence: 1}))
    end

    # A placement-only alt text change should appear next to its image.
    source = Repo.get_by!(Brando.Pages.Page, uri: "campaign-launch")
    join = Repo.get_by!(Brando.Pages.Page.Blocks, entry_id: source.id, sequence: 0)
    ref = Repo.get_by!(Content.Ref, block_id: join.block_id, name: "cover")
    data = %{ref.data | data: %{ref.data.data | alt: "The courtyard in morning light"}}
    ref |> Changeset.change(data: data) |> Repo.update!()
    user
  end

  defp create_media_upload_module do
    user = get_admin_user()

    module =
      Brando.Repo.insert!(%Brando.Content.Module{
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
            uid: Brando.Utils.generate_uid(),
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

  defp create_html_ref_module do
    user = get_admin_user()

    module =
      Brando.Repo.insert!(%Brando.Content.Module{
        type: :liquid,
        uid: Ecto.UUID.generate(),
        name: %{"en" => "Check-in widget", "no" => "Innsjekkingswidget"},
        namespace: %{"en" => "05 LIVE PREVIEW TEST", "no" => "05 LIVE PREVIEW TEST"},
        help_text: %{
          "en" => "HTML ref with a parameter",
          "no" => "HTML-referanse med en parameter"
        },
        class: "checkin-widget",
        multi: false,
        datasource: false,
        code: ~s(<section b-tpl="checkin-widget">{% ref refs.embed %}</section>),
        refs: [
          %Brando.Content.Ref{
            name: "embed",
            description: "Check-in embed",
            uid: Brando.Utils.generate_uid(),
            data: %Brando.Villain.Blocks.HtmlBlock{
              type: "html",
              data: %Brando.Villain.Blocks.HtmlBlock.Data{
                text: ~s(<div class="checkin" data-checkin="{{ checkin_id }}">Check in</div>),
                params: [
                  %Brando.Villain.Blocks.HtmlBlock.Param{
                    key: "checkin_id",
                    label: "Check-in ID",
                    type: :id
                  }
                ],
                values: %{}
              }
            }
          }
        ]
      })

    Brando.Cache.Query.evict_schema(Brando.Content.Module)
    Brando.Content.fetch_module(module.id)
    user
  end

  def authorization(conn, %{"role" => role})
      when role in ["reader", "author", "publisher", "page-deleter", "media", "none"] do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    owner = get_admin_user()
    user = Brando.Users.get_user!(%{matches: %{email: "editor@brandocms.com"}})
    alias Brando.Authorization.{Groups, Scope}

    for scope <- [Scope.installation(owner), Scope.standalone(owner)] do
      {:ok, groups} = Groups.list(scope)
      for group <- groups, do: Groups.remove_member(scope, group.id, user.id)
    end

    base =
      ~w(brando.admin.access brando.profile.read brando.profile.update brando.pages.read brando.files.read brando.images.read)

    keys =
      case role do
        "reader" ->
          base

        "author" ->
          base ++
            ~w(brando.pages.create brando.pages.update brando.pages.duplicate brando.pages.reorder brando.content_modules.read brando.content_module_sets.read brando.content_palettes.read brando.content_containers.read brando.content_table_templates.read)

        "publisher" ->
          base ++ ~w(brando.pages.update brando.pages.publish brando.pages.schedule)

        # Deletes and restores pages, and may not publish them
        "page-deleter" ->
          base ++ ~w(brando.pages.update brando.pages.delete brando.pages.restore)

        # Manages the media libraries, and may read no pages
        "media" ->
          ~w(brando.admin.access brando.profile.read brando.profile.update brando.videos.read brando.videos.update brando.files.read brando.files.update brando.images.read)

        "none" ->
          []
      end

    {:ok, group} = Groups.create(Scope.standalone(owner), %{name: "Test #{role}"}, keys)
    {:ok, :ok} = Groups.add_member(Scope.standalone(owner), group.id, user.id)
    json(conn, %{user_id: user.id})
  end

  # With group authorization: the second editor may edit projects and
  # clients and read no pages, and a project's related entries name a page
  # and a project. Its form shows the page as an entry they can't view
  # (`:entries` input). So does a client's row (`form :related_rows`).
  def masked_entries(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    alias Brando.Authorization.{Catalog, Groups, Scope}
    alias E2eProject.Projects.{Client, InlineRow, Project}

    owner = get_admin_user()
    user = Brando.Users.get_user!(%{matches: %{email: "editor@brandocms.com"}})

    for scope <- [Scope.installation(owner), Scope.standalone(owner)] do
      {:ok, groups} = Groups.list(scope)
      for group <- groups, do: Groups.remove_member(scope, group.id, user.id)
    end

    keys =
      ~w(brando.admin.access brando.profile.read brando.profile.update brando.images.read brando.files.read)

    keys =
      keys ++
        for action <- [:read, :update, :publish],
            schema <- [Project, Client],
            do: Catalog.get(action, schema).key

    {:ok, group} = Groups.create(Scope.standalone(owner), %{name: "Project editors"}, keys)
    {:ok, :ok} = Groups.add_member(Scope.standalone(owner), group.id, user.id)

    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: "Staff handbook",
        uri: "staff-handbook-#{System.unique_integer([:positive])}",
        language: :en,
        status: :published,
        template: "default.html",
        creator_id: owner.id
      })

    attrs = %{status: :published, language: :en, creator_id: owner.id}
    slug = &"#{&1}-#{System.unique_integer([:positive])}"

    client =
      Brando.Repo.insert!(struct(Client, Map.merge(attrs, %{name: "Havglimt", slug: slug.("havglimt")})))

    # What a save of the project requires
    attrs = Map.merge(attrs, %{client_id: client.id, introduction: "<p>By the sea.</p>"})

    related =
      Brando.Repo.insert!(struct(Project, Map.merge(attrs, %{title: "The garden rooms", slug: slug.("garden")})))

    project =
      Brando.Repo.insert!(struct(Project, Map.merge(attrs, %{title: "Havglimt retreat", slug: slug.("havglimt")})))

    {:ok, page_identifier} = Brando.Content.create_identifier(Brando.Pages.Page, page)
    {:ok, related_identifier} = Brando.Content.create_identifier(Project, related)
    join = Project.__schema__(:association, :related_entries).related

    for {identifier, sequence} <- Enum.with_index([page_identifier, related_identifier]),
        do: Brando.Repo.insert!(struct(join, parent_id: project.id, identifier_id: identifier.id, sequence: sequence))

    row =
      Brando.Repo.insert!(%InlineRow{
        client_id: client.id,
        title: "Rooms",
        status: :published,
        sequence: 0
      })

    row_join = InlineRow.__schema__(:association, :related_entries).related

    for {identifier, sequence} <- Enum.with_index([page_identifier, related_identifier]),
        do: Brando.Repo.insert!(struct(row_join, parent_id: row.id, identifier_id: identifier.id, sequence: sequence))

    # The entry a row picks
    {:ok, _} = Brando.Content.create_identifier(Project, project)
    json(conn, %{project_id: project.id, client_id: client.id})
  end

  def user_directory(conn, %{"action" => "create"}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {name, avatar} = create_directory_avatar()

    user = get_admin_user()

    user
    |> Ecto.Changeset.change(
      avatar_id: avatar.id,
      last_seen: ~N[2026-09-07 12:34:00],
      last_login: ~N[2026-09-06 08:15:00]
    )
    |> Brando.Repo.update!()
    |> Brando.Cache.Query.evict()

    # Presence fetches run outside the request's SQL sandbox. Populate its user
    # queries here so both editors see the avatar created in this transaction.
    editor = Brando.Users.get_user!(%{matches: %{email: "editor@brandocms.com"}})
    ids = [to_string(user.id), to_string(editor.id)]
    Brando.Users.get_users_map([to_string(user.id)])
    Brando.Users.get_users_map(ids)
    Brando.Users.get_users_map(Enum.reverse(ids))

    json(conn, %{name: name})
  end

  def user_directory(conn, %{"action" => "cleanup", "name" => name}) do
    Brando.Cache.Query.evict_schema(Brando.Users.User)

    if Regex.match?(~r/^e2e-directory-\d+\.jpg$/, name) do
      File.rm(Path.join([Brando.config(:media_path), "images", name]))
    end

    json(conn, %{ok: true})
  end

  # An editor who has forgotten their password, with an address of their own
  def password_reset(conn, %{"action" => "user"}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    email = "reset-#{System.unique_integer([:positive])}@brandocms.com"
    password = "forgotten password"

    {:ok, user} =
      Brando.Users.create_user(
        %{
          name: "Reset Editor",
          email: email,
          password: password,
          password_confirmation: password,
          language: "en",
          role: :editor,
          active: true
        },
        :system
      )

    json(conn, %{email: user.email})
  end

  # The newest email sent to `to`, from Swoosh's in-memory mailbox
  def password_reset(conn, %{"action" => "mailbox", "to" => to}) do
    email =
      Enum.find(Swoosh.Adapters.Local.Storage.Memory.all(), fn email ->
        Enum.any?(email.to, fn {_name, address} -> address == to end)
      end)

    case email do
      nil -> json(conn, %{})
      email -> json(conn, %{subject: email.subject, text: email.text_body})
    end
  end

  # An editor for the two-factor specs, with an address of their own and no
  # first-login password change. "enabled-user" has two-factor
  # authentication on already: the secret comes back Base32, as the app's
  # setup key, with the recovery codes.
  def two_factor(conn, %{"action" => action}) when action in ["user", "enabled-user"] do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    email = "two-factor-#{System.unique_integer([:positive])}@brandocms.com"
    password = "two factor password"

    {:ok, user} =
      Brando.Users.create_user(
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
      secret = Brando.Users.TwoFactor.new_secret()

      {:ok, codes} =
        Brando.Users.TwoFactor.enable(user, secret, Brando.Users.TwoFactor.current_code(secret), proof: password)

      # The code that turned it on is used up; the spec signs in with the current one.
      import Ecto.Query, only: [from: 2]

      Brando.Repo.update_all(from(s in Brando.Users.Security, where: s.user_id == ^user.id),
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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {:ok, user} = Brando.Users.update_user(id, %{role: role}, :system)
    json(conn, %{id: user.id, role: user.role})
  end

  # Makes every session of `email` last confirm an hour ago, so the next
  # sensitive action asks for the password again (BrandoAdmin.Reauth).
  def two_factor(conn, %{"action" => "stale-sessions", "email" => email}) do
    import Ecto.Query, only: [from: 2]
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    hour_ago = NaiveDateTime.add(NaiveDateTime.utc_now(), -3600, :second)

    {count, _} =
      Brando.Repo.update_all(
        from(t in Brando.Users.UserToken,
          join: u in assoc(t, :user),
          where: u.email == ^email and t.context == "session"
        ),
        set: [confirmed_at: hour_ago]
      )

    json(conn, %{sessions: count})
  end

  # The remote MCP endpoint (Brando.MCP): an administrator with two-factor
  # authentication who may connect tools, and the switch.
  def mcp(conn, %{"action" => "user"}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    email = "mcp-#{System.unique_integer([:positive])}@brandocms.com"
    password = "mcp connect password"

    {:ok, user} =
      Brando.Users.create_user(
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

    secret = Brando.Users.TwoFactor.new_secret()

    {:ok, _codes} =
      Brando.Users.TwoFactor.enable(user, secret, Brando.Users.TwoFactor.current_code(secret), proof: password)

    import Ecto.Query, only: [from: 2]

    Brando.Repo.update_all(from(s in Brando.Users.Security, where: s.user_id == ^user.id),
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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {:ok, admin} = Brando.Users.get_user(%{matches: %{email: "admin@brandocms.com"}})
    tenant = Brando.MCP.tenant(nil, nil)
    :ok = Brando.MCP.set_enabled(tenant, true, admin)
    json(conn, %{resource: Brando.MCP.resource(tenant)})
  end

  # A connection of the user `email` (from "user"), made through the consent
  # screen's own functions, for a spec that calls tools without signing in
  # as that user: its token, its live page, and a page for it to propose to.
  def mcp(conn, %{"action" => "connect", "email" => email}) do
    allow_sandbox(conn)
    user = Brando.Users.get_user!(%{matches: %{email: email}})
    tenant = Brando.MCP.tenant(nil, nil)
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
      "resource" => Brando.MCP.resource(tenant)
    }

    {:ok, request} = Brando.MCP.OAuth.validate(params, user)
    {:ok, url} = Brando.MCP.OAuth.approve(request, user)
    %{"code" => code} = URI.decode_query(URI.parse(url).query)

    {:ok, tokens} =
      Brando.MCP.OAuth.token(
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
      Brando.Repo.one!(
        from(g in Brando.MCP.Grant,
          where: g.user_id == ^user.id,
          order_by: [desc: g.id],
          limit: 1
        )
      )

    {:ok, page} =
      Brando.Pages.create_page(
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
      watch_path: Brando.MCP.Watch.path(grant),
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

    Brando.MCP.Watch.finished(grant_id, "e2e-import", details, {:error, :fixture})
    json(conn, %{images: images})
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
          {Application.get_env(:brando, Brando.Pages.Page)}
        )

    previous = Application.get_env(:brando, Brando.Pages.Page) || []

    Application.put_env(
      :brando,
      Brando.Pages.Page,
      Keyword.put(previous, :translatable, mode: :synchronized)
    )

    send_resp(conn, 200, "")
  end

  def synchronized_pages(conn, %{"action" => "off"}) do
    case Application.get_env(:e2e_project, :synchronized_pages_previous) do
      {nil} -> Application.delete_env(:brando, Brando.Pages.Page)
      {previous} -> Application.put_env(:brando, Brando.Pages.Page, previous)
      nil -> :ok
    end

    Application.delete_env(:e2e_project, :synchronized_pages_previous)
    send_resp(conn, 200, "")
  end

  # An English page whose Norwegian translation is in the trash (#3762), with
  # pages synchronized (`synchronized_pages/2`)
  def trashed_page_translation(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()

    {:ok, source} =
      Brando.Pages.create_page(
        %{
          title: "About us",
          uri: "about-us",
          language: "en",
          template: "default.html",
          status: :published
        },
        user
      )

    {:ok, target} = Brando.Translations.create_target(Brando.Pages.Page, source.id, :no, user)
    {:ok, _} = Brando.Pages.delete_page(target.id, user)
    json(conn, %{source_id: source.id, target_id: target.id})
  end

  # A published English page, "Team", the source of a published Norwegian
  # translation, "Laget" (#3926), with pages synchronized
  # (`synchronized_pages/2`). With `trashed`, the translation is in the trash;
  # with `source=draft`, the source is a draft.
  def translated_page(conn, params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()

    {:ok, source} =
      Brando.Pages.create_page(
        %{
          title: "Team",
          uri: "team",
          language: "en",
          template: "default.html",
          status: if(params["source"] == "draft", do: :draft, else: :published)
        },
        user
      )

    {:ok, target} = Brando.Translations.create_target(Brando.Pages.Page, source.id, :no, user)

    {:ok, target} =
      Brando.Pages.update_page(target.id, %{title: "Laget", status: :published}, user)

    if params["trashed"] == "true", do: {:ok, _} = Brando.Pages.delete_page(target.id, user)

    json(conn, %{source_id: source.id, target_id: target.id})
  end

  # Two cases in the trash: "Old case", which nothing refers to, and
  # "Categorised case", whose category row refers to it and is not deleted
  # with it, so Delete permanently is refused for it (#3927)
  def trashed_projects(conn, _params) do
    alias E2eProject.Projects.{Category, Client, Project, ProjectCategory}

    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    slug = &"#{&1}-#{System.unique_integer([:positive])}"
    attrs = %{status: :draft, language: :en, creator_id: user.id}

    client =
      Brando.Repo.insert!(struct(Client, Map.merge(attrs, %{name: "Trash client", slug: slug.("client")})))

    attrs = Map.merge(attrs, %{client_id: client.id, introduction: "<p>Trashed.</p>"})

    category =
      Brando.Repo.insert!(
        struct(Category, %{
          title: "Trash category",
          slug: slug.("category"),
          language: :en,
          status: :published,
          creator_id: user.id
        })
      )

    [old, categorised] =
      for title <- ["Old case", "Categorised case"] do
        project =
          Brando.Repo.insert!(struct(Project, Map.merge(attrs, %{title: title, slug: slug.("case")})))

        {:ok, _} = E2eProject.Projects.delete_project(project.id, user)
        project
      end

    Brando.Repo.insert!(%ProjectCategory{
      project_id: categorised.id,
      category_id: category.id,
      sequence: 0
    })

    json(conn, %{old_id: old.id, categorised_id: categorised.id})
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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = Brando.Users.get_user!(%{matches: %{email: params["email"] || "admin@brandocms.com"}})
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
    user = Brando.Users.get_user!(%{matches: %{email: email}})
    # Through the context, so presence and caches see the new name
    {:ok, _} = Brando.Users.update_user(user, %{name: name}, :system, show_notification: false)
    send_resp(conn, 200, "")
  end

  def text_sinks(conn, %{"action" => "color-image", "color" => color}) do
    allow_sandbox(conn)
    {_name, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(config_target: "default", dominant_color: color)
      |> Brando.Repo.update!()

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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
  end

  # Media as an upload leaves it once processed, for specs whose subject is
  # not the upload. "files" names files in playwright/fixtures, and "type"
  # what each becomes: a processed image (every size a copy of the file), an
  # image in one gallery, a video record with no file, or a file in the file
  # library. With "entry" (`{"schema", "id"}`), the asset field the config
  # target names takes the image, the video or the gallery.
  def seeded_media(conn, %{"type" => type, "config_target" => target, "files" => names} = params) do
    allow_sandbox(conn)
    user = get_admin_user()
    assets = Enum.map(names, &seed_asset(type, target, &1, user))
    asset = if type == "gallery", do: seed_gallery(target, assets), else: hd(assets)

    with %{"schema" => schema, "id" => id} <- params["entry"] do
      [_type, _schema, field] = String.split(target, ":")
      module = Brando.Assets.ConfigTarget.schema_module!(schema)

      module
      |> Brando.Repo.get!(id)
      |> Ecto.Changeset.change(%{String.to_existing_atom(field <> "_id") => asset.id})
      |> Brando.Repo.update!()
    end

    json(conn, %{id: asset.id, assets: Enum.map(assets, &seeded_json/1)})
  end

  defp seed_asset(type, target, name, _user) when type in ["image", "gallery"] do
    {cfg, resolved_target} = Brando.Uploads.resolve_image_config(target)
    source = Path.expand("../../playwright/fixtures/#{name}", __DIR__)
    file = "e2e-seeded-#{System.unique_integer([:positive])}#{Path.extname(name)}"

    copy = fn folders ->
      relative = Path.join([cfg.upload_path | folders] ++ [file])
      path = Path.join(Brando.config(:media_path), relative)
      File.mkdir_p!(Path.dirname(path))
      File.cp!(source, path)
      relative
    end

    {:ok, image} = Image.open(source)

    Brando.Repo.insert!(%Brando.Images.Image{
      path: copy.([]),
      sizes: Map.new(Map.keys(cfg.sizes), &{&1, copy.([&1])}),
      width: Image.width(image),
      height: Image.height(image),
      formats: [:jpg],
      status: :processed,
      config_target: resolved_target
    })
  end

  defp seed_asset("video", target, name, _user) do
    {_cfg, resolved_target} = Brando.Uploads.resolve_video_config(target)

    Brando.Repo.insert!(%Brando.Videos.Video{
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
    File.cp!(Path.expand("../../playwright/fixtures/#{name}", __DIR__), path)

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

  defp seed_gallery(target, images) do
    Brando.Repo.insert!(%Brando.Galleries.Gallery{
      config_target: target,
      gallery_objects:
        images
        |> Enum.with_index()
        |> Enum.map(fn {image, sequence} -> %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence} end)
    })
  end

  defp seeded_json(%Brando.Images.Image{} = image) do
    image
    |> Map.take([:id, :path, :width, :height, :config_target])
    |> Map.put(:url, Brando.Utils.media_url(image.path))
  end

  defp seeded_json(%Brando.Files.File{} = file),
    do: %{id: file.id, filename: file.filename, url: Brando.Utils.media_url(file)}

  defp seeded_json(asset), do: %{id: asset.id}

  def alt_text_image(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {_name, image} = create_directory_avatar()

    image =
      image
      |> Ecto.Changeset.change(
        config_target: "default",
        title: %{"en" => "Ferries", "no" => "Ferjer"}
      )
      |> Brando.Repo.update!()

    json(conn, %{id: image.id})
  end

  def image_creator(conn, %{"image_id" => image_id}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    {name, avatar} = create_directory_avatar()

    # Keep the active user's row unlocked: presence records their departure on
    # reload outside the test transaction. Use a separate image contributor.
    creator =
      Brando.Repo.insert!(%Brando.Users.User{
        name: "Image contributor",
        email: name <> "@brandocms.com",
        avatar_id: avatar.id
      })

    Brando.Repo.get!(Brando.Images.Image, image_id)
    |> Ecto.Changeset.change(creator_id: creator.id)
    |> Brando.Repo.update!()

    json(conn, %{name: name})
  end

  def dashboard_access(conn, %{"mode" => mode}) when mode in ["author", "reader", "backend"] do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    alias Brando.Authorization.{Groups, Scope}
    owner = get_admin_user()
    user = Brando.Users.get_user!(%{matches: %{email: "editor@brandocms.com"}})
    scope = Scope.standalone(owner)
    {:ok, groups} = Groups.list(scope)
    existing = Enum.find(groups, &(&1.name == "Dashboard browser access"))

    keys =
      case mode do
        "author" -> ~w(brando.admin.access brando.pages.read brando.pages.update)
        "reader" -> ~w(brando.admin.access brando.pages.read)
        "backend" -> ~w(brando.admin.access)
      end

    if existing do
      {:ok, _} =
        Groups.update(scope, existing.id, %{name: existing.name}, keys, existing.lock_version)
    else
      for actor_scope <- [scope, Scope.installation(owner)] do
        {:ok, prior_groups} = Groups.list(actor_scope)
        for group <- prior_groups, do: Groups.remove_member(actor_scope, group.id, user.id)
      end

      {:ok, group} = Groups.create(scope, %{name: "Dashboard browser access"}, keys)
      {:ok, :ok} = Groups.add_member(scope, group.id, user.id)
    end

    json(conn, %{ok: true})
  end

  # A Norwegian source article with one block and one linked item, an English
  # translation of both, and a source change that leaves the translation a
  # pending version: a new block to translate and a new year.
  # The source changes again while its translation is open in the editor.
  # With `source_only`, just the source with its block, for the admin to
  # translate. With `replace_block`, the source's change drops its block and
  # adds another instead of adding one.
  def synchronized_translation(conn, %{"source_id" => source_id, "year" => year} = params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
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
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => module_id,
            "creator_id" => user.id,
            "source" => to_string(E2eProject.SyncTest.Article.Blocks),
            "refs" => [
              %{
                "uid" => Brando.Utils.generate_uid(),
                "name" => "body",
                "data" => %{"type" => "text", "data" => %{"text" => "<p>#{text}</p>"}}
              }
            ]
          },
          user
        )
        |> Brando.Repo.insert!()

      Brando.Repo.insert!(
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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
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
              uid: Brando.Utils.generate_uid(),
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
            "uid" => Brando.Utils.generate_uid(),
            "type" => "module",
            "module_id" => module.id,
            "creator_id" => user.id,
            "source" => to_string(Article.Blocks),
            "refs" => [
              %{
                "uid" => Brando.Utils.generate_uid(),
                "name" => "body",
                "data" => %{"type" => "text", "data" => %{"text" => "<p>#{text}</p>"}}
              }
            ]
          },
          user
        )
        |> Brando.Repo.insert!()

      Brando.Repo.insert!(struct(Article.Blocks, %{entry_id: article.id, block_id: block.id, sequence: sequence}))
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

    for join <- loaded.entry_blocks, ref <- Brando.Repo.preload(join.block, :refs).refs do
      ref
      |> Ecto.Changeset.change(data: %{ref.data | data: %{ref.data.data | text: text}})
      |> Brando.Repo.update!()
    end

    for item <- Brando.Repo.preload(loaded, :items, force: true).items do
      item |> Ecto.Changeset.change(label: "More") |> Brando.Repo.update!()
    end

    {:ok, _} =
      SyncTest.update_article(target.id, %{title: "The source", slug: "the-source"}, user)

    # The source changes.
    if params["replace_block"] do
      for join <- Brando.Repo.preload(source, :entry_blocks, force: true).entry_blocks do
        Brando.Repo.delete!(join)
        Brando.Repo.delete!(%Brando.Content.Block{id: join.block_id})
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
            slug: Brando.Utils.slugify(title),
            language: language,
            status: "published",
            year: 2020
          },
          user
        )

      {:ok, %{id: id}} = Brando.Content.create_identifier(Article, entry)
      url = "/#{language}/#{entry.slug}"

      Brando.Repo.update_all(from(i in Brando.Content.Identifier, where: i.id == ^id),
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
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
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
        "uid" => Brando.Utils.generate_uid(),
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
    image = Brando.Repo.update!(Ecto.Changeset.change(image, sizes: sizes))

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
      Brando.Repo.insert!(%Brando.Galleries.Gallery{
        config_target: "default",
        gallery_objects:
          for(
            sequence <- 0..1,
            do: %Brando.Galleries.GalleryObject{image_id: image.id, sequence: sequence}
          )
      })
    end

    file = fn ->
      Brando.Repo.insert!(%Brando.Files.File{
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
          "uid" => Brando.Utils.generate_uid(),
          "type" => "module",
          "module_id" => module.id,
          "creator_id" => user.id,
          "source" => to_string(Article.Blocks),
          "refs" => refs,
          "vars" => vars
        },
        user
      )
      |> Brando.Repo.insert!()

    Brando.Repo.insert!(struct(Article.Blocks, %{entry_id: source.id, block_id: block.id, sequence: 0}))

    {:ok, target} = Brando.Translations.create_target(Article, source.id, :en, user)

    json(conn, %{source_id: source.id, target_id: target.id})
  end

  def admin_workspaces(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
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
      Brando.Repo.insert!(%Brando.Videos.Video{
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
        Brando.Repo.insert!(%Brando.Pages.Page{
          title: title,
          uri: String.downcase(String.replace(title, " ", "-")),
          language: :en,
          status: status,
          creator_id: owner.id
        })

      Brando.Repo.insert!(%Brando.Content.Identifier{
        schema: Brando.Pages.Page,
        entry_id: page.id,
        title: title,
        status: status,
        language: :en,
        updated_at: DateTime.utc_now(:second)
      })
    end

    json(conn, %{folder_id: folder_id})
  end

  # "Sort by use" in the video and file libraries (#3098): a "Sweep" folder in
  # each, with videos and files that pages show through block refs. "Spring
  # campaign" has a Norwegian translation using one of them, so the two share
  # a folder; one video and one file are used nowhere and stay.
  def media_sweep(conn, _params) do
    alias BrandoAdmin.Images.FolderBrowser

    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    owner = get_admin_user()

    {:ok, video_cfg} = Brando.Videos.get_config_for(%{config_target: "default"})
    {:ok, file_cfg} = Brando.Files.get_config_for(%{config_target: "default"})

    video_folder =
      FolderBrowser.folder_id_for("Sweep", FolderBrowser.scope_for(video_cfg.upload_path))

    file_folder =
      FolderBrowser.folder_id_for("Sweep", FolderBrowser.scope_for(file_cfg.upload_path))

    [teaser, film, walkthrough, _reel] =
      for {title, n} <-
            Enum.with_index([
              "Spring teaser",
              "Spring film",
              "Studio walkthrough",
              "Old showreel"
            ]) do
        Brando.Repo.insert!(%Brando.Videos.Video{
          title: title,
          type: :external_file,
          source_url: "https://example.com/clips/#{n + 1}.mp4",
          width: 1920,
          height: 1080,
          duration: "00:42",
          config_target: "default",
          creator_id: owner.id,
          folder_id: video_folder,
          thumbnail_id: sweep_thumbnail().id
        })
      end

    [price_list, brochure, floor_plan, _old] =
      for {filename, mime} <- [
            {"price-list.xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"},
            {"spring-brochure.pdf", "application/pdf"},
            {"floor-plan.zip", "application/zip"},
            {"old-terms.pdf", "application/pdf"}
          ] do
        Brando.Repo.insert!(%Brando.Files.File{
          filename: filename,
          mime_type: mime,
          filesize: 120_000,
          config_target: "default",
          creator_id: owner.id,
          folder_id: file_folder
        })
      end

    spring =
      sweep_page(owner, "Spring campaign", :en,
        videos: [teaser, film],
        files: [price_list, brochure]
      )

    norwegian = sweep_page(owner, "Vårkampanje", :no, videos: [film], files: [])

    Brando.Repo.insert!(
      struct(Module.concat([Brando.Pages.Page, Alternate]),
        entry_id: norwegian.id,
        linked_entry_id: spring.id
      )
    )

    sweep_page(owner, "Studio visits", :en, videos: [walkthrough], files: [floor_plan])

    json(conn, %{video_folder_id: video_folder, file_folder_id: file_folder})
  end

  defp sweep_page(owner, title, language, media) do
    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: title,
        uri: "#{Brando.Utils.slugify(title)}-#{language}",
        language: language,
        status: :published,
        creator_id: owner.id
      })

    Brando.Content.create_identifier(Brando.Pages.Page, page)

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        type: :module,
        source: to_string(Brando.Pages.Page.Blocks),
        uid: Brando.Utils.generate_uid()
      })

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    refs =
      Enum.map(media[:videos], &{:video_id, &1.id}) ++ Enum.map(media[:files], &{:file_id, &1.id})

    for {{key, id}, n} <- Enum.with_index(refs) do
      Brando.Repo.insert!(
        struct(Brando.Content.Ref, [
          {key, id},
          name: "media_#{n}",
          uid: Brando.Utils.generate_uid(),
          block_id: block.id,
          sequence: n,
          data: %Brando.Villain.Blocks.TextBlock{
            type: "text",
            data: %Brando.Villain.Blocks.TextBlock.Data{text: ""}
          }
        ])
      )
    end

    page
  end

  # A page whose Video Player block (seeded module "video-player") holds a
  # ready Bunny video with MP4s at 360p and 720p in its ref
  # (video-ref-quality.spec.js).
  def video_quality(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    owner = get_admin_user()

    video =
      Brando.Repo.insert!(%Brando.Videos.Video{
        title: "Harbour loop",
        type: :bunny,
        status: :ready,
        width: 1080,
        height: 1350,
        config_target: "default",
        creator_id: owner.id,
        meta: %{
          "bunny" => %{
            "video_guid" => "e2e-quality",
            "has_mp4_fallback" => true,
            "available_resolutions" => "360p,720p"
          }
        }
      })

    page = video_ref_page(owner, video, "Quality ref")
    json(conn, %{page_id: page.id, video_id: video.id})
  end

  # A page whose Video Player block's ref holds a Bunny video still encoding,
  # as another editor's upload is until Bunny's webhook reports it
  # (`/e2e/bunny/webhook`).
  def video_processing(conn, _params) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    owner = get_admin_user()
    guid = Ecto.UUID.generate()

    video =
      Brando.Repo.insert!(%Brando.Videos.Video{
        title: "Harbour loop",
        type: :bunny,
        status: :processing,
        config_target: "default",
        creator_id: owner.id,
        meta: %{"bunny" => %{"video_guid" => guid}}
      })

    page = video_ref_page(owner, video, "Processing ref")
    json(conn, %{page_id: page.id, video_id: video.id, video_guid: guid})
  end

  defp video_ref_page(owner, video, title) do
    page =
      Brando.Repo.insert!(%Brando.Pages.Page{
        title: title,
        uri: "video-ref-#{System.unique_integer([:positive])}",
        template: "default.html",
        language: :en,
        status: :published,
        creator_id: owner.id
      })

    Brando.Content.create_identifier(Brando.Pages.Page, page)

    module =
      Brando.Content.Module
      |> Brando.Repo.get_by!(class: "video-player")
      |> Brando.Repo.preload(:refs)

    block =
      Brando.Repo.insert!(%Brando.Content.Block{
        type: :module,
        module_id: module.id,
        source: to_string(Brando.Pages.Page.Blocks),
        uid: Brando.Utils.generate_uid(),
        creator_id: owner.id
      })

    Brando.Repo.insert!(struct(Brando.Pages.Page.Blocks, %{entry_id: page.id, block_id: block.id, sequence: 0}))

    [template] = module.refs

    Brando.Repo.insert!(%Brando.Content.Ref{
      name: template.name,
      uid: Brando.Utils.generate_uid(),
      block_id: block.id,
      sequence: 0,
      video_id: video.id,
      data: template.data
    })

    page
  end

  # A video thumbnail with a real file behind every size the admin asks for.
  defp sweep_thumbnail do
    {_name, image} = create_directory_avatar()
    {:ok, config} = Brando.Images.get_config_for(%{config_target: "default"})
    sizes = Map.new(Map.keys(config.sizes), &{&1, image.path})

    image
    |> Ecto.Changeset.change(config_target: "default", sizes: sizes)
    |> Brando.Repo.update!()
  end

  defp create_directory_avatar do
    name = "e2e-directory-#{System.unique_integer([:positive])}.jpg"
    relative_path = Path.join("images", name)
    path = Path.join(Brando.config(:media_path), relative_path)
    File.mkdir_p!(Path.dirname(path))
    File.cp!(Path.expand("../../playwright/fixtures/image2.jpg", __DIR__), path)

    avatar =
      Brando.Repo.insert!(%Brando.Images.Image{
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
        |> Brando.Repo.update!()

      Brando.Repo.insert!(%Brando.SEO.Suggestion{
        schema: inspect(Brando.Images.Image),
        entry_id: image.id,
        language: to_string(Brando.Languages.default_language()),
        field: :alt,
        title: title,
        values: %{"en" => "Business cards with a green logo on white", "no" => "Visittkort med grønn logo på hvitt"},
        status: :pending
      })

      image
    end

    project = fn title, language, image_id ->
      project =
        Brando.Repo.insert!(%E2eProject.Projects.Project{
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
    tenant = Brando.MCP.tenant(nil, nil)

    :ok =
      Brando.MCP.put_figma_token(tenant, "figd_e2e-pasted-token-7d3f", admin, expires_on: Date.add(Date.utc_today(), 60))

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

      Brando.Repo.update_all(Brando.MCP.setting_query(tenant),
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
    Brando.Users.get_user!(%{matches: %{email: "admin@brandocms.com"}})
  end

  # Only routed in the sandbox application. Browser tests use the real editor
  # for capture/restore; this injects failures that an editor cannot create.
  def drafts(conn, %{"action" => "media-state", "schema" => type, "entry_id" => id}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)

    schema =
      case type do
        "project" -> E2eProject.Projects.Project
        "page" -> Brando.Pages.Page
      end

    entry_id = if id == "new", do: nil, else: String.to_integer(id)

    entry =
      if entry_id do
        {:ok, entry} = Brando.Blueprint.EntryQuery.get(schema, entry_id)
        Brando.Drafts.Params.snapshot(entry)
      end

    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    identity = Brando.Drafts.identity(schema, entry_id, user.id)
    drafts = Brando.Drafts.list(identity)

    import Ecto.Query, only: [from: 2]

    storage =
      identity
      |> Enum.reduce(Brando.Drafts.EntryDraft, fn
        {key, nil}, query -> from d in query, where: is_nil(field(d, ^key))
        {key, value}, query -> from d in query, where: field(d, ^key) == ^value
      end)
      |> Brando.Repo.all()
      |> Enum.map(
        &%{
          id: &1.id,
          generation: &1.generation,
          empty: &1.payload == %{},
          resolved: !!&1.resolved_at
        }
      )

    counts =
      Map.new(
        [
          images: Brando.Images.Image,
          files: Brando.Files.File,
          videos: Brando.Videos.Video,
          galleries: Brando.Galleries.Gallery
        ],
        fn {key, schema} -> {key, Brando.Repo.aggregate(schema, :count)} end
      )

    json(conn, %{
      entry: entry,
      drafts: Enum.map(drafts, & &1.payload),
      counts: counts,
      storage: storage
    })
  end

  def drafts(conn, %{"action" => "legacy-copies", "entry_id" => id}) do
    import Ecto.Query, only: [from: 2]
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    {:ok, entry} = Brando.Blueprint.EntryQuery.get(Brando.Pages.Page, String.to_integer(id))
    blueprint = Brando.Pages.Page.__form__(:default)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{schema: Brando.Pages.Page, form_blueprint: blueprint}
    }

    blocks = %{"blocks" => Brando.Drafts.Params.snapshot(entry.entry_blocks)}

    payload = %{
      "main" =>
        BrandoAdmin.Components.Form.Drafts.main_params(
          socket,
          Brando.Pages.Page.changeset(entry, %{}, user)
        ),
      "blocks" => blocks,
      "transformers" => %{},
      "modules" => Brando.Drafts.Modules.manifest(blocks)
    }

    identity = Brando.Drafts.identity(Brando.Pages.Page, entry.id, user.id)
    version = Brando.Blueprint.Snapshot.get_current_version(Brando.Pages.Page)

    # Reproduce the legacy data from A-Form: mounting fills owners, positional
    # sequences and default gallery overrides, without an editorial change.
    block_ids = Enum.map(entry.entry_blocks, & &1.block.id)

    Brando.Repo.update_all(from(v in Brando.Content.Var, where: v.block_id in ^block_ids),
      set: [creator_id: nil, sequence: 0]
    )

    for row <- entry.entry_blocks, ref <- row.block.refs, ref.data.type == "gallery" do
      data = %{ref.data | data: %{ref.data.data | gallery_object_overrides: []}}
      ref |> Ecto.Changeset.change(data: data) |> Brando.Repo.update!()
    end

    for _ <- 1..14 do
      {:ok, _} =
        Brando.Drafts.write(
          identity,
          Ecto.UUID.generate(),
          1,
          payload,
          Brando.Drafts.fingerprint(entry),
          version
        )
    end

    json(conn, %{ok: true})
  end

  def drafts(conn, %{"action" => action}) do
    [beam | _] = Plug.Conn.get_req_header(conn, "user-agent")
    Phoenix.Ecto.SQL.Sandbox.allow(beam, Ecto.Adapters.SQL.Sandbox)
    user = get_admin_user()
    Brando.Authorization.Boundary.put_scope(Brando.Authorization.Scope.current(user))
    identity = Brando.Drafts.identity(Brando.Pages.Page, nil, user.id)
    [draft | _] = Brando.Drafts.list(identity)

    case action do
      "duplicates" ->
        for _ <- 1..3 do
          {:ok, _} =
            Brando.Drafts.write(
              identity,
              Ecto.UUID.generate(),
              1,
              draft.payload,
              draft.base_fingerprint,
              draft.schema_version
            )
        end

      "history" ->
        Enum.each(1..10, fn index ->
          payload = put_in(draft.payload, ["main", "title"], "Autumn campaign #{index}")

          {:ok, copy} =
            Brando.Drafts.write(
              identity,
              Ecto.UUID.generate(),
              1,
              payload,
              draft.base_fingerprint,
              draft.schema_version
            )

          copy
          |> Ecto.Changeset.change(updated_at: DateTime.add(draft.updated_at, -index * 60, :second))
          |> Brando.Repo.update!()
        end)

      "change-module" ->
        [row | _] = draft.payload["blocks"]["blocks"]

        {:ok, _} =
          Brando.Content.update_module(row["block"]["module_id"], %{refs: [], vars: []}, user)
    end

    json(conn, %{ok: true})
  end

  def login_user(conn, user) do
    token = Brando.Users.generate_user_session_token(user)

    conn
    |> Plug.Conn.fetch_session()
    |> Plug.Conn.put_session(:user_token, token)
    |> Plug.Conn.put_session(:live_socket_id, "users_sessions:#{Base.url_encode64(token)}")
  end
end
