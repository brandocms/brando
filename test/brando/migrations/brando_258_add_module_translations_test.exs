defmodule Brando.Migrations.Brando258AddModuleTranslationsTest do
  # Not async: the migration locks public.content_modules until the sandbox rolls back
  use Brando.ConnCase

  import Brando.MigrationTemplates

  @template "brando_258_add_module_translations.exs"
  @tenant "tenant_translations_staging"

  defp column(schema), do: List.keyfind(column_definitions(schema, "content_modules"), "translations", 0)

  test "existing modules start with the test schema's empty dictionary in each environment" do
    expected = column("public")
    assert expected
    query!("ALTER TABLE content_modules DROP COLUMN translations")
    create_environment(@tenant, ["content_modules"])

    for schema <- ["public", @tenant] do
      query!("""
      INSERT INTO "#{schema}".content_modules
        (uid, name, namespace, help_text, class, code, type, sequence, inserted_at, updated_at)
      VALUES ('m258', '{"en": "Row"}', '{}', '{}', 'row', '{{ t }}', 'liquid', 0, NOW(), NOW())
      """)
    end

    version = up(@template)

    for schema <- ["public", @tenant] do
      assert column(schema) == expected
      assert rows(~s(SELECT code, translations FROM "#{schema}".content_modules WHERE uid = 'm258')) == [["{{ t }}", %{}]]
    end

    down(@template, version)
    for schema <- ["public", @tenant], do: refute(column(schema))
  end
end
