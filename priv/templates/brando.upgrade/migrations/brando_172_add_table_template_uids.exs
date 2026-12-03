defmodule Brando.Repo.Migrations.Brando172AddTableTemplateUids do
  use Ecto.Migration

  def up do
    # brando_107 and brando_108 give the table templates they make their uids;
    # any other gets one derived from the site's application and its row
    alter table(:content_table_templates) do
      add_if_not_exists :uid, :text
    end

    execute "UPDATE content_table_templates SET uid = md5(#{app_literal()} || ':content_table_templates:public:' || id) WHERE uid IS NULL"
    create unique_index(:content_table_templates, [:uid])

    execute """
    DO $$
    DECLARE tenant_schema text;
    BEGIN
      FOR tenant_schema IN
        SELECT nspname FROM pg_namespace
        WHERE nspname ~ '^tenant_[a-z0-9-]+_[a-z0-9-]+$'
      LOOP
        IF to_regclass(format('%I.content_table_templates', tenant_schema)) IS NOT NULL THEN
          EXECUTE format('ALTER TABLE %I.content_table_templates ADD COLUMN IF NOT EXISTS uid text', tenant_schema);
          EXECUTE format('UPDATE %I.content_table_templates SET uid = md5(%L || id) WHERE uid IS NULL', tenant_schema, #{app_literal()} || ':content_table_templates:' || tenant_schema || ':');
          EXECUTE format('CREATE UNIQUE INDEX IF NOT EXISTS %I ON %I.content_table_templates (uid)', tenant_schema || '_table_templates_uid_index', tenant_schema);
        END IF;
      END LOOP;
    END $$;
    """
  end

  def down do
    execute """
    DO $$
    DECLARE tenant_schema text;
    BEGIN
      FOR tenant_schema IN
        SELECT nspname FROM pg_namespace
        WHERE nspname ~ '^tenant_[a-z0-9-]+_[a-z0-9-]+$'
      LOOP
        IF to_regclass(format('%I.content_table_templates', tenant_schema)) IS NOT NULL THEN
          EXECUTE format('ALTER TABLE %I.content_table_templates DROP COLUMN IF EXISTS uid', tenant_schema);
        END IF;
      END LOOP;
    END $$;
    """

    drop unique_index(:content_table_templates, [:uid])
    alter table(:content_table_templates), do: remove(:uid)
  end

  # The application the site's repo belongs to: another site's rows with the
  # same ids get other uids
  defp app_literal do
    app = to_string(repo().config()[:otp_app])
    "'" <> String.replace(app, "'", "''") <> "'"
  end
end
