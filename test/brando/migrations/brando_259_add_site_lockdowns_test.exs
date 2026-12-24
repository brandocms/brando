defmodule Brando.Migrations.Brando259AddSiteLockdownsTest do
  # Not async: the migration locks public.site_lockdowns until the sandbox rolls back.
  use Brando.ConnCase

  import Brando.MigrationTemplates, only: [down: 2, query!: 1, rows: 1, table?: 2, up: 1]

  @template "brando_259_add_site_lockdowns.exs"

  test "the public switch starts off and standalone has at most one lock" do
    query!("DROP TABLE public.site_lockdowns")
    version = up(@template)
    assert rows("SELECT * FROM public.site_lockdowns") == []
    query!("INSERT INTO public.site_lockdowns (site_id) VALUES (NULL), (NULL) ON CONFLICT DO NOTHING")
    assert rows("SELECT site_id FROM public.site_lockdowns") == [[nil]]
    down(@template, version)
    refute table?("public", "site_lockdowns")
  end
end
