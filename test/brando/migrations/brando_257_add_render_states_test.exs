defmodule Brando.Migrations.Brando257AddRenderStatesTest do
  # Not async: drops the render state table in public inside the sandbox.
  use Brando.ConnCase, async: false
  import Brando.MigrationTemplates

  @template "brando_257_add_render_states.exs"
  @tenant "tenant_render_staging"

  test "creates recovery storage per environment and replays in an archive" do
    query!("DROP TABLE public.content_render_states")
    create_environment(@tenant)
    version = up(@template)
    up(@template)
    for prefix <- ["public", @tenant], do: assert("pending" in columns(prefix, "content_render_states"))
    down(@template, version)
    for prefix <- ["public", @tenant], do: refute(table?(prefix, "content_render_states"))

    up(@template, prefix: @tenant)
    assert table?(@tenant, "content_render_states")
    refute table?("public", "content_render_states")
  end
end
