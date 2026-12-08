defmodule Brando.Migrations.UpgradeConversionUidsTest do
  # Converting a site's templates to modules (brando_107, brando_108) derives
  # the uids of its modules, their refs and the table templates it makes from
  # the legacy rows, so converting the same site again gives the same uids
  # and definitions exported after one conversion adopt the other's modules
  # Not async: sets the node's :otp_app and Mix shell (Brando.UpgradeFromVillainCase)
  use Brando.UpgradeFromVillainCase

  import Brando.Test.Support, only: [put_test_env: 2]

  alias Brando.Content.Definitions
  alias Brando.Content.Definitions.Release

  # Another site's repo: the templates read the application a uid belongs to
  # from the repo they run in
  defmodule AnotherSiteRepo do
    use Ecto.Repo, otp_app: :another_site, adapter: Ecto.Adapters.Postgres
  end

  # A module by what it was made from: its template, the template whose
  # entry template it is, or the Legacy Content Wrapper
  @module_key """
  CASE WHEN m.class = 'legacy-content' THEN 'wrapper'
       WHEN m.parent_id IS NOT NULL THEN 'entry template of ' || m.parent_id
       ELSE 'template ' || m.id END
  """

  setup do
    # brando_125 turns names and namespaces into maps of these languages
    put_test_env(:admin_languages, [[value: "no", text: "Norsk"], [value: "en", text: "English"]])

    path = Path.join(System.tmp_dir!(), "brando-conversion-uids-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(path) end)
    %{path: path}
  end

  test "converting the same site twice gives the same uids, and definitions exported from the first adopt the second",
       %{path: path} do
    converted_site()
    first = uids()

    # Five templates, two entry templates and the wrapper of the site's
    # free-standing blocks
    assert first.modules |> Enum.map(&kind/1) |> Enum.frequencies() == %{
             "template" => 5,
             "entry template" => 2,
             "wrapper" => 1
           }

    # Two table refs of the same name on one template, one more on a
    # template of the same name without a namespace, and a list a block of
    # a third template held
    assert [["List item (items)"], ["Table template"], ["Table template"], ["Table template"]] =
             rows("SELECT name FROM content_table_templates ORDER BY name")

    # The same ref name on two templates and on an entry template, a
    # module and a table template with the same id, all apart
    all = Enum.map(first.modules ++ first.refs ++ first.table_templates, &elem(&1, tuple_size(&1) - 1))
    assert all == Enum.uniq(all)
    assert [[_]] = rows("SELECT 1 FROM content_modules m JOIN content_table_templates t ON t.id = m.id LIMIT 1")
    assert Enum.all?(all, &(&1 =~ ~r/\A[a-z0-9]{32}\z/))

    {:ok, _} = Definitions.export(path, :system)

    reset!()
    convert!()

    assert uids() == first

    # Every definition equals its module here, which a release records as
    # applied. Recording it takes a table lock through the repo by its
    # name, which is the sandboxed test database's, so this plan stops short.
    assert {:ok, report} = Release.plan(path: path, version: "1.0.0", adopt: false)
    assert Enum.reject(report.items, &(&1.action == :noop and &1.state == :in_sync)) == []
    assert Enum.count(report.items, &(&1.kind == "module")) == length(first.modules)
  end

  test "a conversion that failed halfway and ran again gives the same uids" do
    converted_site()
    first = uids()
    first_ids = table_template_ids()

    reset!()
    load_schema()
    insert_site()

    for path <- templates(103..1000) do
      if number(path) in [107, 108] do
        assert_raise RuntimeError, ~r/halfway/, fn -> migrate(path, &fail_at_end/1) end
      end

      migrate(path)
    end

    # The rolled-back inserts used up ids
    assert table_template_ids() != first_ids
    assert uids() == first
  end

  test "templates renamed, moved or added since keep the uids the earlier dump gave them" do
    converted_site()
    first = uids()

    reset!()
    convert!(later: true)
    later = uids()

    assert first.modules -- later.modules == []
    assert first.refs -- later.refs == []
    assert first.table_templates -- later.table_templates == []
    assert length(later.modules) == length(first.modules) + 2
  end

  test "two sites converted from the same rows get different uids" do
    converted_site()
    brando = uids()

    reset!()
    as_another_site()
    convert!()
    another = uids()

    reset!()
    convert!()
    assert uids() == another

    for kind <- [:modules, :refs, :table_templates] do
      assert without_uids(brando[kind]) == without_uids(another[kind])

      assert MapSet.disjoint?(uid_set(brando[kind]), uid_set(another[kind]))
    end
  end

  test "modules and table templates the conversion did not give a uid get one from their row and their site" do
    old_copies = fn ->
      load_schema()
      insert_site()

      Enum.each(templates(103..108), &migrate/1)

      # As the copies of brando_107 and brando_108 before the uids left them
      rows("ALTER TABLE content_modules DROP COLUMN uid")
      rows("ALTER TABLE content_table_templates DROP COLUMN uid")

      Enum.each(templates(109..1000), &migrate/1)

      uids()
    end

    brando = old_copies.()

    assert [[8]] = rows("SELECT count(*) FROM content_modules WHERE uid = md5('brando:content_modules:public:' || id)")

    assert [[4]] =
             rows(
               "SELECT count(*) FROM content_table_templates WHERE uid = md5('brando:content_table_templates:public:' || id)"
             )

    reset!()
    as_another_site()
    another = old_copies.()

    assert [[8]] =
             rows("SELECT count(*) FROM content_modules WHERE uid = md5('another_site:content_modules:public:' || id)")

    assert MapSet.disjoint?(uid_set(brando.modules), uid_set(another.modules))
    assert MapSet.disjoint?(uid_set(brando.table_templates), uid_set(another.table_templates))
  end

  test "a table ref without a name and one with an empty name get table templates of their own" do
    load_schema()
    insert_villain_site()

    insert!(
      """
      INSERT INTO content_modules (name, namespace, class, code, refs, vars, wrapper, inserted_at, updated_at)
      VALUES ('Prices', 'general', 'prices', '', $1, '[]', false, now(), now())
      """,
      [[Map.delete(table_ref("rows", ["A"]), "name"), table_ref("", ["B"])]]
    )

    Enum.each(templates(103..1000), &migrate/1)

    assert [[2]] = rows("SELECT count(DISTINCT uid) FROM content_table_templates WHERE name = 'Table template'")
  end

  test "an environment's modules and table templates get uids from their rows, apart from public's" do
    tenant_uids = fn ->
      load_schema()
      insert_site()
      Enum.each(templates(103..166), &migrate/1)

      rows(~s(CREATE SCHEMA "tenant_acme_staging"))

      # The content tables, with public's modules and table templates as
      # an environment copied them before they had uids
      for [table] <- rows("SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tablename LIKE 'content\\_%'"),
          do: rows(~s[CREATE TABLE "tenant_acme_staging".#{table} (LIKE public.#{table} INCLUDING DEFAULTS)])

      for table <- ~w(content_modules content_table_templates) do
        rows(~s(INSERT INTO "tenant_acme_staging".#{table} SELECT * FROM public.#{table}))
        rows(~s(UPDATE "tenant_acme_staging".#{table} SET uid = NULL))
      end

      Enum.each(templates(167..174), &migrate/1)

      for table <- ~w(content_modules content_table_templates) do
        {rows(~s(SELECT id, uid FROM "tenant_acme_staging".#{table} ORDER BY id)),
         rows(~s(SELECT id, uid FROM public.#{table} ORDER BY id))}
      end
    end

    first = tenant_uids.()
    reset!()
    assert tenant_uids.() == first

    for {tenant, public} <- first do
      assert length(tenant) == length(public)
      assert Enum.all?(tenant, fn [_id, uid] -> is_binary(uid) end)
      assert MapSet.disjoint?(MapSet.new(tenant, fn [_id, uid] -> uid end), MapSet.new(public, fn [_id, uid] -> uid end))
    end
  end

  # The site's repo from here on is one of another application
  defp as_another_site do
    start_supervised!({AnotherSiteRepo, Keyword.put(repo_config(), :name, AnotherSiteRepo)})
    put_test_env(:repo_module, AnotherSiteRepo)
  end

  defp uid_set(rows), do: MapSet.new(rows, &elem(&1, tuple_size(&1) - 1))

  defp without_uids(rows), do: rows |> Enum.map(&Tuple.delete_at(&1, tuple_size(&1) - 1)) |> Enum.sort()

  # `convert!/0`'s site, converted once per run and copied (`start_from/2`)
  defp converted_site, do: start_from(:templates_site, &convert!/0)

  defp convert!(opts \\ []) do
    load_schema()
    insert_site(opts)
    Enum.each(templates(103..1000), &migrate/1)
  end

  defp insert_site(opts \\ []) do
    insert_villain_site()
    insert_templates(opts)
  end

  # The setup's empty database again
  defp reset! do
    for [schema] <- rows("SELECT nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'"),
        do: rows(~s(DROP SCHEMA "#{schema}" CASCADE))

    rows("CREATE SCHEMA public")
  end

  defp fail_at_end(source) do
    String.replace(source, "\n  end\n\n  def down do", "\n    raise \"halfway\"\n  end\n\n  def down do")
  end

  defp uids do
    %{
      modules: tuples("SELECT #{@module_key}, m.uid FROM content_modules m ORDER BY 1"),
      refs:
        tuples(
          "SELECT #{@module_key}, r.name, r.uid FROM content_refs r JOIN content_modules m ON m.id = r.module_id ORDER BY 1, 2"
        ),
      table_templates:
        tuples("""
        SELECT coalesce((SELECT #{@module_key} FROM content_modules m WHERE m.table_template_id = t.id), 'none'), t.name, t.uid
        FROM content_table_templates t ORDER BY 3
        """)
    }
  end

  defp kind({key, _uid}), do: key |> String.replace(~r/ (of )?\d+$/, "")

  defp tuples(sql), do: sql |> rows() |> Enum.map(&List.to_tuple/1)

  defp table_template_ids, do: rows("SELECT id FROM content_table_templates ORDER BY id")

  # Templates as a 0.51 site has them: two named alike, one without a
  # namespace, each with a ref named `title`, the first a multi module with
  # an entry template and two table refs of the same name, and a template whose
  # block holds a list. A later dump of the site has the first renamed, the
  # second in another namespace, and a new template with an entry template.
  def insert_templates(opts \\ []) do
    later? = Keyword.get(opts, :later, false)

    template = fn name, namespace, refs, entry_template ->
      insert!(
        """
        INSERT INTO content_modules (name, namespace, class, code, refs, vars, wrapper, entry_template, inserted_at, updated_at)
        VALUES ($1, $2, 'card', '{% ref refs.title %}', $3, '[]', $4::jsonb IS NOT NULL, $4, now(), now())
        """,
        [name, namespace, refs, entry_template]
      )
    end

    template.(
      if(later?, do: "Tile", else: "Card"),
      "general",
      [text_ref("title", "Title"), table_ref("rows", ["A"]), table_ref("rows", ["B"])],
      %{
        "name" => "Card entry",
        "class" => "card-entry",
        "code" => "{% ref refs.title %}",
        "refs" => [text_ref("title", "Entry")],
        "vars" => []
      }
    )

    template.("Card", if(later?, do: "pages", else: nil), [text_ref("title", "Title"), table_ref("rows", ["C"])], nil)

    [[links_id]] =
      insert!(
        """
        INSERT INTO content_modules (name, namespace, class, code, refs, vars, wrapper, inserted_at, updated_at)
        VALUES ('Links', 'general', 'links', '{% ref refs.items %}', '[]', '[]', false, now(), now())
        """,
        []
      )

    list = %{
      "name" => "items",
      "data" => %{
        "type" => "list",
        "uid" => Brando.Utils.generate_uid(),
        "hidden" => false,
        "data" => %{"rows" => [%{"value" => "<p>One</p>"}]}
      }
    }

    blocks = [
      %{
        "type" => "module",
        "uid" => Brando.Utils.generate_uid(),
        "hidden" => false,
        "data" => %{"module_id" => links_id, "multi" => false, "refs" => [list], "vars" => []}
      }
    ]

    insert!(
      """
      INSERT INTO pages (uri, language, title, template, status, data, inserted_at, updated_at)
      VALUES ('links', 'en', 'Links', 'default.html', 1, $1, now(), now())
      """,
      [blocks]
    )

    if later? do
      template.(
        "Quote",
        "general",
        [text_ref("title", "Quote")],
        %{
          "name" => "Quote entry",
          "class" => "quote-entry",
          "code" => "",
          "refs" => [text_ref("title", "Entry")],
          "vars" => []
        }
      )
    end
  end
end
