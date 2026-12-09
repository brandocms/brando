defmodule Brando.Migrations.UpgradeFrom051Test do
  # Each test rebuilds the 0.51 tables a template expects inside the sandbox
  # transaction and runs the template. Postgres DDL is transactional, so
  # everything is rolled back afterwards.
  # Not async: its DDL rebuilds public tables (images, videos and others) as 0.51 had them,
  # locked until the test ends, so tests beside it that use them would wait
  use ExUnit.Case
  use Brando.ConnCase

  alias BrandoIntegration.Repo

  @templates Application.app_dir(:brando, "priv/templates/brando.upgrade/migrations")

  defp run_template(name) do
    [{module, _bytecode}] = Code.compile_file(Path.join(@templates, name))

    try do
      Ecto.Migrator.up(Repo, System.unique_integer([:positive]), module, log: false, migration_lock: false)
    after
      :code.purge(module)
      :code.delete(module)
    end
  end

  defp query!(sql, params \\ []), do: Repo.query!(sql, params)

  defp rows(sql, params \\ []), do: query!(sql, params).rows

  defp table_exists?(table) do
    rows("SELECT to_regclass($1)::text", [table]) != [[nil]]
  end

  describe "brando_80" do
    test "drops app foreign keys to images_series and keeps their ids" do
      query!("ALTER TABLE images DROP COLUMN config_target")
      query!("CREATE TABLE images_categories (id bigserial PRIMARY KEY, name text)")

      query!("""
      CREATE TABLE images_series (
        id bigserial PRIMARY KEY, name text, slug text, cfg jsonb,
        image_category_id bigint CONSTRAINT imageseries_image_category_id_fkey REFERENCES images_categories
      )
      """)

      query!("ALTER TABLE images ADD COLUMN image_series_id bigint REFERENCES images_series")
      query!("CREATE TABLE legacy_posts (id bigserial PRIMARY KEY, image_series_id bigint REFERENCES images_series)")
      # An app table pointing at the categories as well
      query!(
        "CREATE TABLE legacy_albums (id bigserial PRIMARY KEY, image_category_id bigint REFERENCES images_categories)"
      )

      [[category_id]] = rows("INSERT INTO images_categories (name) VALUES ('Posts') RETURNING id")

      [[series_id]] =
        rows("INSERT INTO images_series (name, slug, image_category_id) VALUES ('A', 'a', $1) RETURNING id", [
          category_id
        ])

      [[post_id]] = rows("INSERT INTO legacy_posts (image_series_id) VALUES ($1) RETURNING id", [series_id])

      run_template("brando_80_extract_embeds_one_image_fields.exs")

      refute table_exists?("images_series")
      refute table_exists?("images_categories")
      assert rows("SELECT image_series_id FROM legacy_posts") == [[series_id]]

      assert rows("SELECT table_name, entry_id, image_series_id FROM _legacy_image_series_fks") ==
               [["legacy_posts", post_id, series_id]]
    end
  end

  describe "brando_92" do
    test "reads a jsonb file column, as 0.51 generated them" do
      {blueprint, field} = legacy_asset_table(:file)
      table = blueprint.__schema__(:source)
      user = Brando.Factory.insert(:random_user)
      file = %{"path" => "files/site/cv.pdf", "size" => 1024, "mimetype" => "application/pdf"}

      [[entry_id]] =
        rows(
          ~s[INSERT INTO "#{table}" ("#{field}", creator_id, inserted_at, updated_at) VALUES ($1, $2, now(), now()) RETURNING id],
          [file, user.id]
        )

      run_template("brando_92_extract_files_embeds_one.exs")

      assert [[file_id]] = rows(~s[SELECT "#{field}_id" FROM "#{table}" WHERE id = $1], [entry_id])

      assert rows("SELECT filename, filesize, mime_type FROM files WHERE id = $1", [file_id]) ==
               [["cv.pdf", 1024, "application/pdf"]]
    end
  end

  # The first Blueprint with an asset of `type`, its table a bare one in the
  # 0.51 shape, with the real one moved aside: the asset a jsonb column
  defp legacy_asset_table(type) do
    {blueprint, field} =
      Enum.find_value(Brando.Blueprint.list_blueprints(), fn blueprint ->
        Enum.find_value(Brando.Blueprint.Assets.__assets__(blueprint), fn
          %{type: ^type, name: name} -> {blueprint, name}
          _ -> nil
        end)
      end)

    table = blueprint.__schema__(:source)
    if table_exists?(table), do: query!(~s[ALTER TABLE "#{table}" RENAME TO "#{table}_saved"])

    query!(~s[CREATE TABLE "#{table}" (
      id bigserial PRIMARY KEY, "#{field}" jsonb, creator_id bigint,
      inserted_at timestamp(0) NOT NULL, updated_at timestamp(0) NOT NULL
    )])

    {blueprint, field}
  end

  describe "brando_95" do
    test "stops with a clear message when the site has its own videos table" do
      # The test database already has Brando's videos table, standing in for
      # a 0.51 site's own.
      assert table_exists?("videos")

      assert_raise RuntimeError, ~r/already has one.*rename table\(:videos\)/s, fn ->
        run_template("brando_95_extract_videos_embeds_one.exs")
      end
    end

    test "reads a jsonb video column, as 0.51 generated them" do
      query!("DROP TABLE videos CASCADE")
      {blueprint, field} = legacy_asset_table(:video)
      table = blueprint.__schema__(:source)

      video = %{
        "source" => "vimeo",
        "url" => "https://vimeo.com/76979871",
        "remote_id" => "76979871",
        "width" => 640,
        "height" => 360
      }

      user = Brando.Factory.insert(:random_user)

      [[entry_id]] =
        rows(
          ~s[INSERT INTO "#{table}" ("#{field}", creator_id, inserted_at, updated_at) VALUES ($1, $2, now(), now()) RETURNING id],
          [video, user.id]
        )

      run_template("brando_95_extract_videos_embeds_one.exs")

      assert [[video_id]] = rows(~s[SELECT "#{field}_id" FROM "#{table}" WHERE id = $1], [entry_id])

      assert rows("SELECT source, url, remote_id, width, height FROM videos WHERE id = $1", [video_id]) ==
               [["vimeo", "https://vimeo.com/76979871", "76979871", 640, 360]]
    end
  end

  describe "brando_146" do
    test "numbers gallery objects by (sequence, id), so ties keep one order" do
      {blueprint, field} =
        Enum.find_value(Brando.Blueprint.list_blueprints(), fn blueprint ->
          Enum.find_value(Brando.Blueprint.Assets.__assets__(blueprint), fn
            %{type: :gallery, name: name} -> {blueprint, name}
            _ -> nil
          end)
        end)

      table = blueprint.__schema__(:source)

      # A bare table in the 0.51 shape, with the real one moved aside
      if table_exists?(table), do: query!(~s[ALTER TABLE "#{table}" RENAME TO "#{table}_saved"])
      query!(~s[CREATE TABLE "#{table}" (id bigserial PRIMARY KEY, image_series_id bigint)])

      query!("CREATE TABLE _legacy_image_series (id bigint, name text, slug text, cfg jsonb)")
      query!("CREATE TABLE _legacy_image_series_images (image_id bigint, image_series_id bigint, sequence integer)")
      query!("CREATE TABLE _legacy_image_series_fks (table_name text, entry_id bigint, image_series_id bigint)")

      images = for _ <- 1..4, do: Brando.Factory.insert(:image)
      [a, b, c, d] = Enum.map(images, & &1.id)

      # Two ties on 0, a null, and one ahead of them in insertion order
      for {image_id, sequence} <- [{c, 0}, {a, 0}, {d, nil}, {b, 1}] do
        query!("INSERT INTO _legacy_image_series_images VALUES ($1, 7, $2)", [image_id, sequence])
      end

      [[entry_id]] =
        rows(~s[INSERT INTO "#{table}" (image_series_id) VALUES (7) RETURNING id])

      query!("INSERT INTO _legacy_image_series_fks VALUES ($1, $2, 7)", [table, entry_id])

      run_template("brando_146_migrate_image_series_to_galleries.exs")

      [[gallery_id]] = rows(~s[SELECT "#{field}_id" FROM "#{table}" WHERE id = $1], [entry_id])

      assert rows(
               "SELECT image_id, sequence FROM galleries_gallery_objects WHERE gallery_id = $1 ORDER BY sequence",
               [gallery_id]
             ) == [[a, 0], [c, 1], [d, 2], [b, 3]]
    end
  end

  describe "brando_69, brando_75 and brando_76" do
    setup do
      default_language = Application.get_env(:brando, :default_language)
      Application.put_env(:brando, :default_language, "no")
      on_exit(fn -> Application.put_env(:brando, :default_language, default_language) end)
    end

    test "give the site's records its default language, one identity and SEO per language" do
      # Back to the 0.51 shape: one row each, no language
      for {table, old} <- [{"sites_identities", "sites_identity"}, {"sites_seos", "sites_seo"}] do
        query!("DELETE FROM #{table}")
        query!("ALTER TABLE #{table} DROP COLUMN language CASCADE")
        query!("ALTER TABLE #{table} RENAME TO #{old}")
      end

      query!("CREATE TABLE sites_global_categories (id bigserial PRIMARY KEY, key text)")
      query!("INSERT INTO sites_global_categories (key) VALUES ('system')")

      [[identity_id]] =
        rows("""
        INSERT INTO sites_identity (name, alternate_name, inserted_at, updated_at)
        VALUES ('ES', 'Example Society', now(), now()) RETURNING id
        """)

      query!("""
      INSERT INTO sites_seo (base_url, fallback_meta_title, inserted_at, updated_at)
      VALUES ('https://example.com', 'Example Society', now(), now())
      """)

      run_template("brando_69_add_language_to_global_categories.exs")
      run_template("brando_75_add_language_to_identity.exs")
      run_template("brando_76_add_language_to_seo.exs")

      assert rows("SELECT language FROM sites_global_categories") == [["no"]]

      # The existing row keeps its id and becomes the default language's
      assert rows("SELECT language FROM sites_identities WHERE id = $1", [identity_id]) == [["no"]]

      assert rows("SELECT language, name FROM sites_identities ORDER BY language") ==
               [["en", "ES"], ["no", "ES"]]

      assert rows("SELECT language, fallback_meta_title FROM sites_seos ORDER BY language") ==
               [["en", "Example Society"], ["no", "Example Society"]]
    end
  end
end
