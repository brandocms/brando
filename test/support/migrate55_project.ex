defmodule Brando.Migrate55Project do
  @moduledoc false
  # The legacy application the Mix.Tasks.Brando.Migrate55*Test files migrate

  import Igniter.Test, only: [apply_igniter!: 1, assert_unchanged: 2, test_project: 1]

  alias Mix.Tasks.Brando.Migrate55

  @blueprint_path "lib/legacy_app/projects/project.ex"
  @repo_path "lib/legacy_app/repo.ex"
  @brando_config_path "config/brando.exs"
  @config_path "config/config.exs"
  @package_json_path "assets/package.json"
  @vite_config_path "assets/frontend/vite.config.js"
  @deployment_config_path "deployment.cfg"
  @fabfile_path "fabfile.py"
  @gettext_script_path "scripts/sync_gettext.sh"
  @legacy_task_path "lib/mix/brando.upgrade.ex"
  @legacy_templates "priv/templates/brando.migrate/legacy_upgrade_tasks"

  # A Blueprint as `mix brando.migrate54` on Brando 0.54 left it: 0.54 syntax
  # throughout, but a custom listing row that still relies on implicit imports.
  @blueprint_054 """
  defmodule LegacyApp.Projects.Project do
    use Brando.Blueprint,
      application: "LegacyApp",
      domain: "Projects",
      schema: "Project",
      singular: "project",
      plural: "projects"

    trait Brando.Trait.Blocks

    attribute :title, :string

    relations do
      relation :blocks, :has_many, module: :blocks
    end

    datasources do
      datasource :all do
        type :list
        list {__MODULE__, :list_all, [status: :published]}
      end
    end

    listings do
      listing do
        query %{order: "asc title"}
        filter label: "Title", key: "title"
        component &__MODULE__.listing_row/1
      end
    end

    forms do
      form do
        default_params %{status: :draft}

        fieldset do
          input :title, :text
        end
      end
    end

    def list_all(_module, _language, _vars), do: []

    def listing_row(assigns) do
      ~H\"""
      <.cover image={@entry.cover} />
      <.update_link entry={@entry}>{@entry.title}</.update_link>
      \"""
    end
  end
  """

  @repo """
  defmodule LegacyApp.Repo do
    use Ecto.Repo,
      otp_app: :legacy_app,
      adapter: Ecto.Adapters.Postgres
  end
  """

  @brando_config """
  import Config

  config :brando,
    otp_app: :legacy_app,
    repo_module: LegacyApp.Repo
  """

  @config """
  import Config

  config :legacy_app, ecto_repos: [LegacyApp.Repo]
  """

  @package_json """
  {
    "dependencies": {
      "phoenix_live_view": "1.0.18",
      "unrelated": "1.0.0"
    }
  }
  """

  @vite_config """
  export default defineConfig({
    css: { devSourcemap: true },
    build: {
      sourcemap: true, // we want to debug our code in production
    },
  })
  """

  @deployment_config """
  [DEPLOYMENT]
  PROJECT_MODULE = LegacyApp
  PROJECT_NAME = legacy_app
  PROD_URL = https://example.com
  DB_PASS = legacy-secret
  DOCKER_HOST =
  SSH_USER = deploy
  SSH_PASS = legacy-ssh-secret
  SSH_HOST = example.com
  SSH_PORT = 2222
  """

  @fabfile """
  GLUE_SETTINGS = {
      'project_name': PROJECT_NAME,
      'project_group': 'web',
      'prod': {
          'project_base': '/sites/prod',
          'process_name': '%s_prod' % PROJECT_NAME,
          'db_name': '%s_prod' % PROJECT_NAME,
          'db_user': PROJECT_NAME,
      }
  }

  def prod():
      env.flavor = 'prod'
      env.mix_env = 'prod'
      env.dockerfile = 'Dockerfile'
  """

  def blueprint_path, do: @blueprint_path
  def brando_config_path, do: @brando_config_path
  def config_path, do: @config_path
  def package_json_path, do: @package_json_path
  def vite_config_path, do: @vite_config_path
  def deployment_config_path, do: @deployment_config_path
  def fabfile_path, do: @fabfile_path
  def gettext_script_path, do: @gettext_script_path
  def legacy_task_path, do: @legacy_task_path
  def blueprint_054, do: @blueprint_054
  def brando_config, do: @brando_config
  def config, do: @config
  def package_json, do: @package_json
  def deployment_config, do: @deployment_config

  def assert_idempotent(igniter, path) do
    rerun = igniter |> apply_igniter!() |> include_test_files() |> Migrate55.igniter()
    assert_unchanged(rerun, path)
  end

  def migrate(blueprint, overrides \\ %{}) do
    blueprint |> migrate_files(overrides) |> Migrate55.igniter()
  end

  def migrate_files(blueprint, overrides) do
    files =
      %{
        @blueprint_path => blueprint,
        @repo_path => @repo,
        @brando_config_path => @brando_config,
        @config_path => @config,
        @package_json_path => @package_json,
        @vite_config_path => @vite_config,
        @deployment_config_path => @deployment_config,
        @fabfile_path => @fabfile,
        @gettext_script_path => legacy_gettext_script(),
        @legacy_task_path => legacy_task("0.54")
      }
      |> Map.merge(overrides)
      |> Enum.reject(fn {_path, contents} -> is_nil(contents) end)
      |> Map.new()

    [app_name: :legacy_app, files: files]
    |> test_project()
    |> include_test_files()
  end

  defp legacy_gettext_script do
    File.read!(Application.app_dir(:brando, "priv/templates/brando.migrate/legacy_sync_gettext/sync_gettext.0.54.sh"))
  end

  def legacy_task(version) do
    File.read!(Application.app_dir(:brando, [@legacy_templates, "brando.upgrade.#{version}.ex"]))
  end

  def include_test_files(igniter) do
    Enum.reduce(Map.keys(igniter.assigns.test_files), igniter, fn path, igniter ->
      Igniter.include_existing_file(igniter, path)
    end)
  end

  def source(igniter, path) do
    igniter.rewrite
    |> Rewrite.source!(path)
    |> Rewrite.Source.get(:content)
  end
end
