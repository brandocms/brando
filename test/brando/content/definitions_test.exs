defmodule Brando.Content.DefinitionsTest do
  # Not async: sets :markdown_sources for the node; creates tenant schemas
  use ExUnit.Case, async: false
  use Brando.ConnCase

  alias Brando.Content.{Block, Definitions, Module, Ref, TableTemplate, Var}
  alias Brando.Content.Definition.{Model, Snapshot, Value}
  alias Brando.{Factory, Repo, Tenant}
  alias Ecto.Changeset

  setup do
    user = Factory.insert(:random_user)
    path = Path.join(System.tmp_dir!(), "brando-import-#{System.unique_integer([:positive])}")
    File.mkdir_p!(path)
    File.cp!("test/fixtures/definitions/hero.exs.txt", Path.join(path, "hero.exs"))
    {:ok, bundle} = Definitions.read(path)
    on_exit(fn -> File.rm_rf!(path) end)
    %{user: user, path: path, bundle: bundle}
  end

  defp apply_bundle!(bundle, user) do
    assert {:ok, plan} = Definitions.plan(bundle, user)
    assert {:ok, result} = Definitions.apply(plan, user)
    result
  end

  defp snapshot do
    {bundle, _} = Snapshot.take!()
    bundle
  end

  defp hero, do: Repo.get_by!(Module, uid: "hero-test") |> Repo.preload([:refs, :vars])

  defp edit(bundle, fun), do: Map.update!(bundle, "modules", fn [module] -> [fun.(module)] end)

  test "planning is read-only; create, export, import is an identity-preserving no-op", c do
    assert {:ok, plan} = Definitions.plan(c.bundle, c.user)
    assert [%{action: :create}] = plan.items
    assert Repo.aggregate(Module, :count) == 0
    assert {:ok, %{changes: [%{action: :create}]}} = Definitions.apply(plan, c.user)
    before = hero()
    assert before.version == 1

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    assert {:ok, bundle} = Definitions.read(exported.directory)
    assert bundle == exported.bundle
    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert [%{action: :noop}] = plan.items
    assert {:ok, %{changes: [], refresh: []}} = Definitions.apply(plan, c.user)
    assert hero() == before
    assert Repo.aggregate(Module, :count) == 1
    assert Repo.aggregate(Ref, :count) == 1
    assert Repo.aggregate(Var, :count) == 1
  end

  defp translated(bundle, translations) do
    edit(bundle, &Map.merge(&1, %{"type" => "liquid", "code" => "{{ t.email }}", "translations" => translations}))
  end

  @email %{"email" => %{"en" => "Email", "no" => "E-post"}}

  for key <- ["assets", "object_id"] do
    test "translation key #{key} is text even when it names an asset token", c do
      image = Factory.insert(:image)
      translations = Map.put(@email, unquote(key), %{"en" => "cover", "no" => "Forside"})

      bundle =
        c.bundle
        |> translated(translations)
        |> edit(&put_in(&1, ["refs", Access.at(0), "assets", "image"], "cover"))
        |> Map.put("source", "another-installation")

      assert {:ok, plan} = Definitions.plan(bundle, c.user, references: %{"cover" => image.id})
      assert {:ok, _} = Definitions.apply(plan, c.user)
      assert hero().translations == translations
      assert hd(hero().refs).image_id == image.id
      assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
      assert {:ok, read} = Definitions.read(exported.directory)
      assert hd(read["modules"])["translations"] == translations
      assert %{changes: []} = apply_bundle!(read, c.user)
    end
  end

  test "canonicalizing a binding does not rewrite a translation", c do
    definition = hd(translated(c.bundle, %{"assets" => %{"en" => "cover"}})["modules"])
    bindings = %{"cover" => %{"kind" => "image", "id" => 42}}
    assert Brando.Content.Definition.References.canonical(definition, bindings) == definition
  end

  test "an admin switch to HEEx is rejected and the Liquid dictionary still exports", c do
    apply_bundle!(translated(c.bundle, @email), c.user)
    changeset = Module.changeset(hero(), %{"type" => "heex"}, c.user)
    assert {:error, invalid} = Repo.update(changeset)
    assert {message, _} = invalid.errors[:type]
    assert message =~ "Liquid"
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    assert {:ok, read} = Definitions.read(exported.directory)
    assert [%{"type" => "liquid", "translations" => @email}] = read["modules"]
    assert %{changes: []} = apply_bundle!(read, c.user)
  end

  test "a hand-built bundle cannot put a dictionary on a HEEx module", c do
    bundle = edit(c.bundle, &Map.put(&1, "translations", @email))
    assert {:error, message} = Definitions.plan(bundle, c.user)
    assert message =~ "Liquid"
    assert {:ok, _plan} = Definitions.plan(c.bundle, c.user)
  end

  test "a metadata-only edit to a translated module needs no preloaded vars", c do
    apply_bundle!(translated(c.bundle, @email), c.user)
    module = Repo.get!(Module, hero().id)
    refute Ecto.assoc_loaded?(module.vars)
    changeset = Module.changeset(module, %{class: "new"}, :system)
    assert changeset.valid?, inspect(changeset.errors)
    assert {:ok, %{class: "new", translations: @email}} = Repo.update(changeset)
  end

  test "adding translations checks a stored t var even when unloaded", c do
    bundle = edit(c.bundle, &Map.merge(&1, %{"type" => "liquid", "code" => "{{ t }}"}))
    apply_bundle!(edit(bundle, &put_in(&1, ["vars", Access.at(0), "key"], "t")), c.user)
    module = Repo.get!(Module, hero().id)
    assert Module.changeset(module, %{class: "new"}, :system).valid?
    changeset = Module.changeset(module, %{translations: @email}, :system)
    assert {message, _} = changeset.errors[:vars]
    assert message =~ "variable named t"
  end

  test "a HEEx bundle cannot bypass dictionary validation with a null value", c do
    bundle = edit(c.bundle, &Map.put(&1, "translations", nil))
    assert {:error, message} = Definitions.plan(bundle, c.user)
    assert message =~ "expected a translations map"
  end

  test "stored modules still export after adding a site language", c do
    apply_bundle!(translated(c.bundle, @email), c.user)
    path = Path.join(c.path, "out")
    assert {:ok, exported} = Definitions.export(path, c.user)
    assert {:ok, exported_bundle} = Definitions.read(path)
    assert exported_bundle == exported.bundle
    assert {:ok, %{items: [%{action: :noop}]}} = Definitions.plan(exported_bundle, c.user)

    put_test_env(:languages, Brando.Languages.languages() ++ [[value: "sv", text: "Svenska"]])
    assert {:ok, again} = Definitions.export(Path.join(c.path, "again"), c.user)
    assert again.bundle["modules"] == exported_bundle["modules"]
    assert {:error, message} = Definitions.read(again.directory)
    assert message =~ "missing translation for sv"
  end

  test "exported legacy empty values use reader normalization without changing stored records", c do
    apply_bundle!(c.bundle, c.user)
    module = hero()
    [ref] = module.refs
    [var] = module.vars
    module |> Changeset.change(help_text: nil) |> Repo.update!()
    ref |> Changeset.change(description: "") |> Repo.update!()
    var |> Changeset.change(value: "") |> Repo.update!()
    before = hero()

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "legacy"), c.user)
    assert {:ok, bundle} = Definitions.read(exported.directory)
    assert bundle == exported.bundle
    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert [%{action: :noop}] = plan.items
    assert {:ok, %{changes: []}} = Definitions.apply(plan, c.user)
    assert hero() == before

    changed = edit(bundle, &Map.put(&1, "class", "updated"))
    result = apply_bundle!(changed, c.user)
    assert {:ok, plan} = Definitions.plan(result.bundle, c.user)
    assert [%{action: :noop}] = plan.items
  end

  # brandocms/brando#2886: a Brando upgrade that adds a field to a block type
  # exports every untouched module with a new empty key.
  test "a field a block type gained since export doesn't make the definition a conflict", c do
    result = apply_bundle!(c.bundle, c.user)
    assert result.bundle["baseline"]["version"] == 2

    [current] = snapshot()["modules"]
    data = get_in(current, ["refs", Access.at(0), "data", "data"])
    added = Enum.find_value(data, fn {key, value} -> if is_nil(value), do: key end)
    assert added, "the header block needs an empty field to stand in for a new one"
    before_upgrade = update_in(current, ["refs", Access.at(0), "data", "data"], &Map.delete(&1, added))

    edited = edit(result.bundle, &Map.put(&1, "class", "edited"))
    v2 = put_in(edited, ["baseline", "modules", "hero-test"], Value.baseline_digest(before_upgrade))
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(v2, c.user)

    # Lockfiles from before baseline version 2 hold exact digests: still compared exactly.
    v1 = Map.put(edited, "baseline", %{"modules" => %{"hero-test" => Value.digest(before_upgrade)}})
    assert {:ok, %{items: [%{action: :conflict}]}} = Definitions.plan(v1, c.user)
  end

  test "a var setting Brando added since export doesn't make the definition a conflict", c do
    result = apply_bundle!(c.bundle, c.user)

    [current] = snapshot()["modules"]
    before_upgrade = update_in(current, ["vars", Access.at(0)], &Map.delete(&1, "link_default_type"))

    edited = edit(result.bundle, &Map.put(&1, "class", "edited"))
    stale = put_in(edited, ["baseline", "modules", "hero-test"], Value.baseline_digest(before_upgrade))
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(stale, c.user)
  end

  # The link var's settings, in hero.exs after the theme var
  defp with_link_var(c, settings) do
    source = File.read!(Path.join(c.path, "hero.exs"))

    link_var = """
        end

        var :cta, :link do
          label "Call to action"
          settings #{settings}
        end
      end
    """

    File.write!(
      Path.join(c.path, "hero.exs"),
      String.replace(source, "    end\n  end\n\n  template", link_var <> "\n  template")
    )

    assert {:ok, bundle} = Definitions.read(c.path)
    bundle
  end

  for {name, settings} <- [
        {"its default tab", "link_default_type: :identifier"},
        {"an empty link of that type, as before the setting", "link_type: :identifier"}
      ] do
    test "a link var opening on Content by #{name} imports as the file says", c do
      result = c |> with_link_var(unquote(settings)) |> apply_bundle!(c.user)

      cta = Enum.find(hero().vars, &(&1.key == "cta"))
      assert %{link_default_type: :identifier, link_type: :identifier} = cta
      assert {:ok, plan} = Definitions.plan(result.bundle, c.user)
      assert [%{action: :noop}] = plan.items
    end
  end

  # brando_224 gives a stored empty Content link the default it implied
  test "a Content default brando_224 backfilled doesn't make the definition a conflict", c do
    result = c |> with_link_var("link_type: :identifier") |> apply_bundle!(c.user)

    [current] = snapshot()["modules"]
    cta = Enum.find_index(current["vars"], &(&1["key"] == "cta"))
    assert get_in(current, ["vars", Access.at(cta), "link_default_type"]) == "identifier"
    before_upgrade = update_in(current, ["vars", Access.at(cta)], &Map.delete(&1, "link_default_type"))

    edited = edit(result.bundle, &Map.put(&1, "class", "edited"))
    stale = put_in(edited, ["baseline", "modules", "hero-test"], Value.baseline_digest(before_upgrade))
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(stale, c.user)
  end

  # brando_225 renames html vars to rich_text
  test "an html var reads as rich_text, and the rename doesn't make the definition a conflict", c do
    source = File.read!(Path.join(c.path, "hero.exs"))

    html_var = """
        end

        var :intro, :html do
          label "Intro"
        end
      end
    """

    File.write!(
      Path.join(c.path, "hero.exs"),
      String.replace(source, "    end\n  end\n\n  template", html_var <> "\n  template")
    )

    assert {:ok, bundle} = Definitions.read(c.path)
    result = apply_bundle!(bundle, c.user)

    assert %{type: :rich_text} = Enum.find(hero().vars, &(&1.key == "intro"))
    assert {:ok, %{items: [%{action: :noop}]}} = Definitions.plan(result.bundle, c.user)

    [current] = snapshot()["modules"]
    intro = Enum.find_index(current["vars"], &(&1["key"] == "intro"))
    assert get_in(current, ["vars", Access.at(intro), "type"]) == "rich_text"
    before_upgrade = put_in(current, ["vars", Access.at(intro), "type"], "html")

    edited = edit(result.bundle, &Map.put(&1, "class", "edited"))
    stale = put_in(edited, ["baseline", "modules", "hero-test"], Value.baseline_digest(before_upgrade))
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(stale, c.user)
  end

  # brando_234 made var instructions a language map
  test "instructions recorded as a string before brando_234 don't make the definition a conflict", c do
    source = File.read!(Path.join(c.path, "hero.exs"))

    File.write!(
      Path.join(c.path, "hero.exs"),
      String.replace(source, ~s(label "Theme"), ~s(label "Theme"\n      instructions "Pick one"))
    )

    assert {:ok, bundle} = Definitions.read(c.path)
    result = apply_bundle!(bundle, c.user)

    [current] = snapshot()["modules"]
    assert [%{"instructions" => %{"en" => "Pick one"}}] = current["vars"]
    before_upgrade = put_in(current, ["vars", Access.at(0), "instructions"], "Pick one")

    edited = edit(result.bundle, &Map.put(&1, "class", "edited"))
    stale = put_in(edited, ["baseline", "modules", "hero-test"], Value.baseline_digest(before_upgrade))
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(stale, c.user)
  end

  test "instructions saved in the admin with other languages left blank equal the file's text", c do
    source = File.read!(Path.join(c.path, "hero.exs"))

    File.write!(
      Path.join(c.path, "hero.exs"),
      String.replace(source, ~s(label "Theme"), ~s(label "Theme"\n      instructions "Pick one"))
    )

    assert {:ok, bundle} = Definitions.read(c.path)
    apply_bundle!(bundle, c.user)

    # As the module editor saves them: one input per admin language
    [var] = hero().vars
    var |> Changeset.change(instructions: %{"en" => "Pick one", "no" => ""}) |> Repo.update!()
    assert [%{instructions: %{"en" => "Pick one", "no" => nil}}] = hero().vars

    assert {:ok, %{items: [%{action: :noop}]}} = Definitions.plan(bundle, c.user)

    # and digests as the text did before brando_234, as the baselines compare
    [stored] = snapshot()["modules"]
    before_upgrade = put_in(stored, ["vars", Access.at(0), "instructions"], "Pick one")
    assert Snapshot.digest(stored) == Snapshot.digest(before_upgrade)
  end

  test "instructions moved to another language are a change", c do
    source = File.read!(Path.join(c.path, "hero.exs"))
    with = &String.replace(source, ~s(label "Theme"), ~s(label "Theme"\n      instructions #{&1}))
    File.write!(Path.join(c.path, "hero.exs"), with.(~s(%{"en" => "Pick one"})))
    assert {:ok, bundle} = Definitions.read(c.path)
    apply_bundle!(bundle, c.user)

    File.write!(Path.join(c.path, "hero.exs"), with.(~s(%{"no" => "Pick one"})))
    assert {:ok, moved} = Definitions.read(c.path)
    assert {:ok, %{items: [%{action: :update}]}} = Definitions.plan(moved, c.user)
  end

  # Every copy of an empty link opens on the default tab, so the module var's
  # own link type there is no part of the definition
  test "an empty link left on the other tab exports and reimports unchanged", c do
    c |> with_link_var("link_default_type: :identifier") |> apply_bundle!(c.user)
    cta = Enum.find(hero().vars, &(&1.key == "cta"))
    cta |> Changeset.change(link_type: :url) |> Repo.update!()

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    assert {:ok, bundle} = Definitions.read(exported.directory)
    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert [%{action: :noop}] = plan.items
  end

  test "a file stating an empty link's type and another default imports as it says", c do
    result = c |> with_link_var("link_default_type: :identifier, link_type: :url") |> apply_bundle!(c.user)

    assert {:ok, plan} = Definitions.plan(result.bundle, c.user)
    assert [%{action: :noop}] = plan.items
  end

  test "a link var opening on URL stores its default empty", c do
    c |> with_link_var("link_default_type: :url") |> apply_bundle!(c.user)
    assert %{link_default_type: nil, link_type: :url} = Enum.find(hero().vars, &(&1.key == "cta"))
  end

  test "baseline digests leave empty values out, and still see real changes" do
    definition = %{"class" => "hero", "refs" => [%{"data" => %{"text" => "Hi", "level" => 1}}]}
    grown = put_in(definition, ["refs", Access.at(0), "data", "placeholder"], nil)
    grown = Map.merge(grown, %{"flag" => false, "note" => "", "tags" => [], "config" => %{"unset" => nil}})

    assert Value.baseline_digest(grown) == Value.baseline_digest(definition)
    refute Value.digest(grown) == Value.digest(definition)
    refute Value.baseline_digest(Map.put(definition, "flag", true)) == Value.baseline_digest(definition)

    refute Value.baseline_digest(put_in(definition, ["refs", Access.at(0), "data", "level"], 2)) ==
             Value.baseline_digest(definition)
  end

  test "updates settings and defaults once while preserving identities and editor content", c do
    apply_bundle!(c.bundle, c.user)
    before = hero()
    [ref] = before.refs
    [var] = before.vars

    block =
      %Block{}
      |> Changeset.change(%{
        uid: "editor-block",
        type: :module,
        module_id: before.id,
        module_version: before.version,
        creator_id: c.user.id,
        source: Brando.Pages.Page.Blocks,
        sequence: 0
      })
      |> Repo.insert!()

    editor_ref =
      %Ref{}
      |> Ref.changeset(
        %{
          "uid" => "editor-ref",
          "name" => ref.name,
          "block_id" => block.id,
          "data" => %{"type" => "header", "data" => %{"level" => 1, "text" => "Editor headline"}}
        },
        c.user
      )
      |> Repo.insert!()

    editor_var =
      %Var{block_id: block.id}
      |> Var.changeset(
        %{"key" => var.key, "type" => "select", "label" => "Theme", "value" => "dark"},
        c.user,
        nil,
        validate_var_values: false
      )
      |> Repo.insert!()

    bundle =
      snapshot()
      |> edit(fn definition ->
        definition
        |> put_in(["refs", Access.at(0), "data", "data", "level"], 2)
        |> put_in(["refs", Access.at(0), "data", "data", "text"], "New default")
        |> put_in(["vars", Access.at(0), "width"], "full")
        |> put_in(["vars", Access.at(0), "options"], [%{"label" => %{"en" => "Dark mode"}, "value" => "dark"}])
      end)

    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert [%{action: :update, block_count: 1}] = plan.items
    assert {:ok, %{refresh: [%{status: :requested}]}} = Definitions.apply(plan, c.user)
    after_import = hero()
    assert after_import.id == before.id
    assert after_import.version == before.version + 1
    assert hd(after_import.refs).id == ref.id
    assert hd(after_import.refs).uid == ref.uid
    assert hd(after_import.vars).id == var.id
    assert hd(after_import.vars).width == :full
    assert Repo.get!(Ref, editor_ref.id).data.data.text == "Editor headline"
    assert Repo.get!(Ref, editor_ref.id).data.data.level == 2
    assert Repo.get!(Var, editor_var.id).value == "dark"
    assert Repo.get!(Block, block.id).module_version == after_import.version
    assert %{changes: []} = apply_bundle!(bundle, c.user)
    assert hero() == after_import
  end

  test "baseline conflicts and changes after planning never overwrite the target", c do
    apply_bundle!(c.bundle, c.user)
    exported = snapshot()
    desired = edit(exported, &Map.put(&1, "code", "<p>Desired</p>"))
    assert {:ok, plan} = Definitions.plan(desired, c.user)
    assert [%{action: :update}] = plan.items
    hero() |> Module.changeset(%{code: "<p>Admin edit</p>"}, c.user) |> Repo.update!()
    assert {:error, message} = Definitions.apply(plan, c.user)
    assert message =~ "target changed"
    assert hero().code == "<p>Admin edit</p>"
    assert {:ok, conflicting} = Definitions.plan(desired, c.user)
    assert [%{action: :conflict, reason: "target changed since export"}] = conflicting.items
    assert {:error, _} = Definitions.apply(conflicting, c.user)
  end

  test "a change that needs a migration blocks the entire bundle", c do
    apply_bundle!(c.bundle, c.user)
    before = hero()
    bundle = snapshot() |> edit(&put_in(&1, ["vars", Access.at(0), "type"], "string"))
    [definition] = c.bundle["modules"]
    new = definition |> Map.put("uid", "new-hero") |> Map.put("refs", [])
    bundle = Map.update!(bundle, "modules", &(&1 ++ [new]))
    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert Enum.any?(plan.items, &(&1.action == :migration_required))
    assert {:error, _} = Definitions.apply(plan, c.user)
    assert Repo.aggregate(Module, :count) == 1
    assert hero() == before
  end

  test "children and table dependencies round-trip and selecting a child includes its tree", c do
    [child] = c.bundle["modules"]
    table = %{"kind" => "table_template", "uid" => "table-uid", "name" => "Rows", "vars" => child["vars"]}
    child = Map.put(child, "table_template", table["uid"])

    parent =
      child
      |> Map.merge(%{
        "uid" => "parent",
        "multi" => true,
        "children" => [child["uid"]],
        "refs" => [],
        "vars" => [],
        "table_template" => nil
      })

    bundle = %{c.bundle | "modules" => [parent, child], "table_templates" => [table]} |> Model.canonicalize()
    apply_bundle!(bundle, c.user)
    assert hero().parent_id == Repo.get_by!(Module, uid: "parent").id
    assert hero().table_template_id == Repo.get_by!(TableTemplate, uid: "table-uid").id
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "tree"), c.user, uids: ["hero-test"])
    assert length(exported.bundle["modules"]) == 2
    assert {:ok, imported} = Definitions.read(exported.directory)
    assert imported == exported.bundle
    assert %{changes: []} = apply_bundle!(imported, c.user)
    assert Repo.aggregate(TableTemplate, :count) == 1
  end

  test "gallery override references bind to the image or video the override is for", c do
    # Images and videos are numbered separately; give both the same id.
    image = Factory.insert(:image)
    video = Factory.insert(:video, id: image.id)
    Ecto.Adapters.SQL.query!(Repo.repo(), "SELECT setval('videos_id_seq', (SELECT max(id) FROM videos))")

    overrides = [
      %{"object_id" => "still", "object_type" => "image", "title" => "Still"},
      %{"object_id" => "clip", "object_type" => "video", "title" => "Clip"}
    ]

    bundle =
      c.bundle
      |> edit(fn definition ->
        put_in(definition, ["refs", Access.at(0), "data"], %{
          "type" => "gallery",
          "data" => %{"gallery_object_overrides" => overrides}
        })
      end)
      |> Map.put("source", "another-installation")

    assert {:ok, plan} = Definitions.plan(bundle, c.user, references: %{"still" => image.id, "clip" => video.id})
    assert {:ok, _} = Definitions.apply(plan, c.user)
    [ref] = hero().refs

    assert Enum.map(ref.data.data.gallery_object_overrides, &{&1.object_type, &1.object_id, &1.title}) == [
             {:image, to_string(image.id), "Still"},
             {:video, to_string(video.id), "Clip"}
           ]

    exported = snapshot()
    [definition] = exported["modules"]
    tokens = Enum.map(hd(definition["refs"])["data"]["data"]["gallery_object_overrides"], & &1["object_id"])

    assert Enum.map(tokens, &exported["references"][&1]) == [
             %{"kind" => "image", "id" => image.id},
             %{"kind" => "video", "id" => video.id}
           ]

    assert %{changes: []} = apply_bundle!(exported, c.user)

    # Earlier exports recorded the same (media) ids under a `gallery_object` kind.
    legacy =
      Map.update!(exported, "references", fn references ->
        Map.new(references, fn {token, binding} -> {token, %{binding | "kind" => "gallery_object"}} end)
      end)

    assert %{changes: []} = apply_bundle!(legacy, c.user)
    assert hero().refs == [ref]
  end

  test "new installations require explicit external asset mappings", c do
    image = Factory.insert(:image)
    destination = Factory.insert(:image)
    [definition] = c.bundle["modules"]
    definition = put_in(definition, ["refs", Access.at(0), "assets", "image"], "cover")

    bundle =
      %{c.bundle | "modules" => [definition]}
      |> Map.merge(%{
        "source" => "another-installation",
        "baseline" => %{"modules" => %{"hero-test" => "source-digest"}},
        "references" => %{"cover" => %{"kind" => "image", "id" => image.id}}
      })

    assert {:error, message} = Definitions.plan(bundle, c.user)
    assert message =~ "requires a destination reference mapping"
    assert {:ok, plan} = Definitions.plan(bundle, c.user, references: %{"cover" => destination.id})
    assert [%{action: :create}] = plan.items
    assert {:ok, _} = Definitions.apply(plan, c.user)
    assert hd(hero().refs).image_id == destination.id
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "assets"), c.user)
    assert {:ok, read} = Definitions.read(exported.directory)
    assert read == exported.bundle
    assert %{changes: []} = apply_bundle!(read, c.user)
  end

  test "invalid templates and reserved variables fail before writing", c do
    assert {:error, _} = Definitions.plan(edit(c.bundle, &Map.put(&1, "code", "<div>")), c.user)
    bad = edit(c.bundle, &put_in(&1, ["vars", Access.at(0), "key"], "block"))
    assert {:error, message} = Definitions.plan(bad, c.user)
    assert message =~ "reserved"
    assert Repo.aggregate(Module, :count) == 0
  end

  test "Markdown sources require destination mappings and preserve pins on round-trip", c do
    %{bundle: bundle, source: source, version: version, mappings: mappings} = markdown_fixture(c)
    assert {:error, message} = Definitions.plan(bundle, c.user)
    assert message =~ "requires a destination reference mapping"
    assert {:ok, plan} = Definitions.plan(bundle, c.user, references: mappings)
    assert {:ok, _} = Definitions.apply(plan, c.user)
    before = hero()
    [ref] = before.refs
    assert ref.data.data.source_id == source.id
    assert ref.data.data.version_id == version.id
    assert ref.data.data.policy == :pinned
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "markdown"), c.user)
    assert {:ok, read} = Definitions.read(exported.directory)
    assert read == exported.bundle
    assert %{changes: []} = apply_bundle!(read, c.user)
    assert hero() == before

    other =
      Repo.insert!(%Brando.MarkdownSources.Source{
        name: "Other",
        connection: "docs",
        ref: "refs/heads/main",
        path: "other.md"
      })

    assert {:error, message} = Definitions.plan(bundle, c.user, references: %{mappings | "document" => other.id})
    assert message =~ "Choose an available source and an exact version"
    assert hero() == before
  end

  # Creating modules takes a superuser, who may publish Markdown sources too:
  # a module-create grant left from before stops the import at the module.
  test "module import needs a superuser, whatever grant a group holds", c do
    %{bundle: bundle, mappings: mappings} = markdown_fixture(c)
    put_test_env(:authorization_mode, :groups)
    alias Brando.Authorization.{Catalog, Grant, Groups, Migration, Scope}
    owner = Factory.insert(:random_user, role: :superuser)
    assert {:ok, _} = Migration.run()
    editor = Factory.insert(:random_user, role: :user)
    scope = Scope.standalone(owner)
    grants = ["brando.admin.access", "brando.markdown_sources.read"]
    assert {:ok, group} = Groups.create(scope, %{name: "Module authors"}, grants)
    Repo.insert!(%Grant{group_id: group.id, permission_key: Catalog.get(:create, Module).key})
    assert {:ok, :ok} = Groups.add_member(scope, group.id, editor.id)
    assert {:error, message} = Definitions.plan(bundle, editor, references: mappings)
    assert message =~ "forbidden"
    assert Repo.aggregate(Module, :count) == 0
  end

  defp markdown_fixture(c) do
    put_test_env(:markdown_sources,
      connections: %{
        "docs" => %{repository: "acme/docs", repository_id: 42, secret: String.duplicate("s", 40), destinations: [nil]}
      }
    )

    source =
      Repo.insert!(%Brando.MarkdownSources.Source{
        name: "Docs",
        connection: "docs",
        ref: "refs/heads/main",
        path: "start.md"
      })

    version =
      Repo.insert!(%Brando.MarkdownSources.Version{
        source_id: source.id,
        commit: String.duplicate("a", 40),
        markdown: "first",
        html: "<p>first</p>",
        content_hash: "first",
        repository: "acme/docs",
        path: source.path
      })

    bundle =
      edit(c.bundle, fn definition ->
        put_in(definition, ["refs", Access.at(0), "data"], %{
          "type" => "markdown_source",
          "data" => %{"source_id" => "document", "version_id" => "revision", "policy" => "pinned"}
        })
      end)

    %{
      bundle: Map.put(bundle, "source", "another-installation"),
      source: source,
      version: version,
      mappings: %{"document" => source.id, "revision" => version.id}
    }
  end

  test "missing baselines, deleted definitions, wrong scopes and shared overrides are rejected", c do
    apply_bundle!(c.bundle, c.user)
    before = snapshot()
    # Without a lockfile, the apply this database recorded is the baseline
    assert {:ok, plan} = Definitions.plan(edit(c.bundle, &Map.put(&1, "class", "changed")), c.user)
    assert [%{action: :update, baseline: :applied}] = plan.items
    # Without that either, there is none
    Repo.delete_all(Brando.Content.DefinitionApply)
    assert {:ok, plan} = Definitions.plan(edit(c.bundle, &Map.put(&1, "class", "changed")), c.user)
    assert [%{action: :conflict, state: :never_applied}] = plan.items
    assert {:ok, plan} = Definitions.plan(before, c.user)
    put_test_env(:tenancy_mode, :multi)

    Tenant.with_prefix("tenant_other_staging", fn ->
      assert {:error, message} = Definitions.apply(plan, c.user)
      assert message =~ "another installation or environment"
    end)

    put_test_env(:tenancy_mode, :none)
    hero() |> Changeset.change(deleted_at: DateTime.utc_now() |> DateTime.truncate(:second)) |> Repo.update!()
    assert {:error, message} = Definitions.plan(before, c.user)
    assert message =~ "deleted or unavailable"
  end

  test "export never overwrites authored files", c do
    apply_bundle!(c.bundle, c.user)
    assert {:error, message} = Definitions.export(c.path, c.user)
    assert message =~ "new directory"
    assert File.read!(Path.join(c.path, "hero.exs")) == File.read!("test/fixtures/definitions/hero.exs.txt")
  end

  test "an import keeps the file list an export wrote to the lock", c do
    assert {:ok, plan} = Definitions.plan(c.bundle, c.user)
    assert {:ok, _} = Definitions.apply(plan, c.user)
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)

    lock_path = Path.join(exported.directory, "modules.lock.json")
    assert %{"files" => [_ | _] = files} = lock_path |> File.read!() |> Jason.decode!()

    import_args = ["import", "--from", exported.directory, "--user", to_string(c.user.id)]
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)

    assert %{"files" => ^files, "baseline" => %{}} = lock_path |> File.read!() |> Jason.decode!()
  end

  test "the CLI dry run preserves files and imports advance the baseline for the next edit", c do
    import_args = ["import", "--from", c.path, "--user", to_string(c.user.id)]
    source = File.read!(Path.join(c.path, "hero.exs"))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args ++ ["--dry-run"]) end)
    assert Repo.aggregate(Module, :count) == 0
    refute File.exists?(Path.join(c.path, "modules.lock.json"))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert File.read!(Path.join(c.path, "hero.exs")) == source
    File.write!(Path.join(c.path, "hero.exs"), String.replace(source, "class \"hero\"", "class \"new-class\""))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert hero().class == "new-class"
    version = hero().version
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert hero().version == version
    assert {:ok, [%{status: :requested}]} = Definitions.refresh(["hero-test"], c.user)
  end

  test "select option labels are language maps; plain ones are read as the default language", c do
    import_args = ["import", "--from", c.path, "--user", to_string(c.user.id)]
    source = File.read!(Path.join(c.path, "hero.exs"))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert [%{options: [%{label: %{"en" => "Light"}}, %{label: %{"en" => "Dark"}}]}] = hero().vars

    translated =
      String.replace(
        source,
        ~s(options [{"Light", "light"}, {"Dark", "dark"}]),
        ~s(options [%{"label" => %{"en" => "Light", "no" => "Lys"}, "value" => "light"}, {"Dark", "dark"}])
      )

    refute translated == source
    File.write!(Path.join(c.path, "hero.exs"), translated)
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)

    assert [%{options: [%{label: %{"en" => "Light", "no" => "Lys"}, value: "light"}, %{label: %{"en" => "Dark"}}]}] =
             hero().vars

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    [file] = Path.wildcard(Path.join(exported.directory, "**/*.exs"))
    assert File.read!(file) =~ ~s(%{"label" => %{"en" => "Light", "no" => "Lys"}, "value" => "light"})
  end

  test "a var label is a language map; a plain one is read as the default language", c do
    import_args = ["import", "--from", c.path, "--user", to_string(c.user.id)]
    source = File.read!(Path.join(c.path, "hero.exs"))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert [%{label: %{"en" => "Theme"}}] = hero().vars

    translated = String.replace(source, ~s(label "Theme"), ~s(label %{"en" => "Theme", "no" => "Tema"}))
    File.write!(Path.join(c.path, "hero.exs"), translated)
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert [%{label: %{"en" => "Theme", "no" => "Tema"}}] = hero().vars

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    [file] = Path.wildcard(Path.join(exported.directory, "**/*.exs"))
    assert File.read!(file) =~ ~s(label %{"en" => "Theme", "no" => "Tema"})
  end

  # brandocms/brando#3541
  test "var instructions take a plain string or a language map, through import and export", c do
    import_args = ["import", "--from", c.path, "--user", to_string(c.user.id)]
    source = File.read!(Path.join(c.path, "hero.exs"))
    plain = String.replace(source, ~s(label "Theme"), ~s(label "Theme"\n      instructions "Pick one"))
    File.write!(Path.join(c.path, "hero.exs"), plain)
    assert {:ok, bundle} = Definitions.read(c.path)
    assert [%{"vars" => [%{"instructions" => %{"en" => "Pick one"}}]}] = bundle["modules"]
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert [%{instructions: %{"en" => "Pick one"}}] = hero().vars

    translated =
      String.replace(plain, ~s(instructions "Pick one"), ~s(instructions %{"en" => "Pick one", "no" => "Velg én"}))

    File.write!(Path.join(c.path, "hero.exs"), translated)
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert [%{instructions: %{"en" => "Pick one", "no" => "Velg én"}}] = hero().vars

    assert {:ok, exported} = Definitions.export(Path.join(c.path, "out"), c.user)
    [file] = Path.wildcard(Path.join(exported.directory, "**/*.exs"))
    assert File.read!(file) =~ ~s(instructions %{"en" => "Pick one", "no" => "Velg én"})
    assert {:ok, reread} = Definitions.read(exported.directory)
    assert reread == exported.bundle
    assert {:ok, plan} = Definitions.plan(reread, c.user)
    assert [%{action: :noop}] = plan.items
  end

  test "a bundle's invalid var names the module and the var when planning", c do
    bad =
      edit(c.bundle, fn module ->
        update_in(module["vars"], fn [var] -> [Map.put(var, "placeholder", %{"no" => "x"})] end)
      end)

    assert Definitions.plan(bad, c.user) ==
             {:error, ~s|module "hero-test": var "theme": placeholder must be a string (got a map)|}
  end

  test "mix brando.modules import prints the readable error, not an inspected one", c do
    source = File.read!(Path.join(c.path, "hero.exs"))
    File.write!(Path.join(c.path, "hero.exs"), String.replace(source, "width :half", "width :huge"))

    error =
      assert_raise Mix.Error, fn ->
        Mix.Tasks.Brando.Modules.run(["import", "--from", c.path, "--user", to_string(c.user.id)])
      end

    assert error.message ==
             ~s|Module definitions: hero.exs: var "theme": width must be one of full, half, third, fourth, auto, fill (got "huge")|
  end

  test "a module without `multi` can be imported again after the database stores false", c do
    # content_modules.multi defaults to false in a real database, so `multi`
    # left out of a definition must normalise to false too. Normalised to nil,
    # the two would never digest alike, and every later import of the
    # untouched module would be refused as "target changed since export".
    import_args = ["import", "--from", c.path, "--user", to_string(c.user.id)]
    source = File.read!(Path.join(c.path, "hero.exs"))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    hero() |> Changeset.change(multi: false) |> Repo.update!()

    File.write!(Path.join(c.path, "hero.exs"), String.replace(source, "class \"hero\"", "class \"new-class\""))
    ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Brando.Modules.run(import_args) end)
    assert hero().class == "new-class"
  end

  test "tenant imports only update the selected environment and public library access is refused", c do
    apply_bundle!(c.bundle, c.user)
    original = hero()
    put_test_env(:tenancy_mode, :multi)

    for prefix <- ["tenant_dsl_staging", "tenant_dsl_production"] do
      Ecto.Adapters.SQL.query!(Repo.repo(), ~s(CREATE SCHEMA "#{prefix}"))

      for table <-
            ~w(content_modules content_table_templates content_refs content_vars content_blocks content_definition_applies content_palettes content_containers) do
        Ecto.Adapters.SQL.query!(
          Repo.repo(),
          ~s|CREATE TABLE "#{prefix}"."#{table}" (LIKE public."#{table}" INCLUDING ALL)|
        )
      end
    end

    assert {:error, message} = Definitions.plan(c.bundle, c.user)
    assert message =~ "select a site/environment"

    Tenant.with_prefix("tenant_dsl_staging", fn ->
      apply_bundle!(c.bundle, c.user)
      bundle = snapshot() |> edit(&Map.put(&1, "class", "staging"))
      apply_bundle!(bundle, c.user)
      assert hero().class == "staging"
    end)

    Tenant.with_prefix("tenant_dsl_production", fn -> assert Repo.aggregate(Module, :count) == 0 end)
    assert Repo.get!(Module, original.id, prefix: "public").class == "hero"
    assert Tenant.current_prefix() == nil
  end

  test "authorization is checked again at apply and denied exports write no files", c do
    put_test_env(:authorization_mode, :groups)
    {:ok, _} = Brando.Authorization.Migration.run()
    denied = Factory.insert(:random_user, role: :user, config: %Brando.Users.UserConfig{})
    assert {:error, "authorization: forbidden"} = Definitions.plan(c.bundle, denied)
    assert {:ok, plan} = Definitions.plan(c.bundle, c.user)
    assert {:error, "authorization: forbidden"} = Definitions.apply(plan, denied)
    assert {:ok, _} = Definitions.apply(plan, c.user)
    output = Path.join(c.path, "forbidden")
    assert {:error, _} = Definitions.export(output, denied)
    refute File.exists?(output)
    assert {:ok, _} = Definitions.export(Path.join(c.path, "permitted"), c.user)
  end

  test "a stored default whose option has gone imports as it is, where the var is new", c do
    option = %Brando.Content.Var.Option{label: %{"en" => "Small"}, value: "small"}
    var = %Var{key: "kind", label: %{"en" => "Kind"}, type: :select, value: "gone", options: [option], sequence: 9}
    record = Brando.Content.Definition.Model.stored_var_record(var)
    bundle = edit(c.bundle, fn module -> Map.update!(module, "vars", &(&1 ++ [record])) end)

    apply_bundle!(bundle, c.user)
    assert %{type: :select, value: "gone", options: [%{value: "small"}]} = Enum.find(hero().vars, &(&1.key == "kind"))
  end

  test "a late database failure rolls back earlier definitions in the same import", c do
    [first] = c.bundle["modules"]
    second = first |> Map.put("uid", "zz-fail") |> Map.put("refs", [])
    bundle = Map.put(c.bundle, "modules", [first, second])

    Ecto.Adapters.SQL.query!(
      Repo.repo(),
      "ALTER TABLE content_modules ADD CONSTRAINT reject_dsl_test CHECK (uid <> 'zz-fail')"
    )

    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert {:error, message} = Definitions.apply(plan, c.user)
    assert message =~ "no definitions were committed"
    assert Repo.aggregate(Module, :count) == 0
    assert Repo.aggregate(Ref, :count) == 0
    assert Repo.aggregate(Var, :count) == 0
  end

  test "a shared override and a borrowed ref UID cannot be imported as local definitions", c do
    apply_bundle!(c.bundle, c.user)
    local = hero()
    bundle = snapshot()
    local |> Changeset.change(source_module_id: 123) |> Repo.update!()
    assert {:error, message} = Definitions.plan(bundle, c.user)
    assert message =~ "shared-library overrides"
    assert {:error, _} = Definitions.export(Path.join(c.path, "shared"), c.user, uids: [local.uid])

    child =
      local
      |> Map.from_struct()
      |> Map.take(Model.module_fields())
      |> Map.merge(%{uid: "shared-child", parent_id: local.id})

    child = %Module{} |> Module.changeset(child, c.user) |> Repo.insert!()
    assert {:ok, exported} = Definitions.export(Path.join(c.path, "local-only"), c.user)
    assert exported.bundle["modules"] == []
    assert {:ok, empty} = Definitions.read(exported.directory)
    assert empty == exported.bundle
    assert %{changes: []} = apply_bundle!(empty, c.user)
    child_bundle = edit(c.bundle, &Map.merge(&1, %{"uid" => child.uid, "refs" => []}))
    assert {:error, message} = Definitions.plan(child_bundle, c.user)
    assert message =~ "shared-library descendants"
    Repo.delete!(child)
    Repo.update!(Changeset.change(local, source_module_id: nil))
    borrowed = edit(c.bundle, &Map.put(&1, "uid", "new-lineage"))
    assert {:error, message} = Definitions.plan(borrowed, c.user)
    assert message =~ "ref UID belongs"
  end

  test "new asset tokens can replace and clear defaults without losing baseline bindings", c do
    first = Factory.insert(:image)
    second = Factory.insert(:image)
    bundle = edit(c.bundle, &put_in(&1, ["refs", Access.at(0), "assets", "image"], "cover"))
    assert {:ok, plan} = Definitions.plan(bundle, c.user, references: %{"cover" => first.id})
    assert {:ok, applied} = Definitions.apply(plan, c.user)
    assert {:error, message} = Definitions.plan(applied.bundle, c.user, references: %{"cover" => second.id})
    assert message =~ "new token"
    replaced = edit(applied.bundle, &put_in(&1, ["refs", Access.at(0), "assets", "image"], "replacement"))
    assert {:ok, plan} = Definitions.plan(replaced, c.user, references: %{"replacement" => second.id})
    assert [%{action: :update}] = plan.items
    assert {:ok, applied} = Definitions.apply(plan, c.user)
    assert hd(hero().refs).image_id == second.id
    cleared = edit(applied.bundle, &put_in(&1, ["refs", Access.at(0), "assets", "image"], nil))
    apply_bundle!(cleared, c.user)
    assert hd(hero().refs).image_id == nil
  end

  test "attaching a newly created table to an existing module requires a migration", c do
    apply_bundle!(c.bundle, c.user)
    bundle = snapshot() |> edit(&Map.put(&1, "table_template", "new-table"))
    table = %{"kind" => "table_template", "uid" => "new-table", "name" => "Rows", "vars" => []}
    bundle = Map.put(bundle, "table_templates", [table])
    assert {:ok, plan} = Definitions.plan(bundle, c.user)
    assert Enum.any?(plan.items, &(&1.uid == "hero-test" and &1.action == :migration_required))
    assert {:error, _} = Definitions.apply(plan, c.user)
    assert Repo.aggregate(TableTemplate, :count) == 0
    assert hero().table_template_id == nil
  end
end
