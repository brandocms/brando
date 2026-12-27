defmodule Brando.Migrations.Brando259AddSiteLockdownsTest do
  # Not async: the migration locks public.site_lockdowns until the sandbox rolls back.
  use Brando.ConnCase

  import Brando.MigrationTemplates, only: [down: 2, query!: 1, rows: 1, table?: 2, up: 1]

  @template "brando_259_add_site_lockdowns.exs"

  test "the switch starts off, has at most one lock per site and follows site deletion" do
    query!("DROP TABLE public.site_lockdowns")
    version = up(@template)
    assert rows("SELECT * FROM public.site_lockdowns") == []
    query!("INSERT INTO public.site_lockdowns (site_id) VALUES (NULL), (NULL) ON CONFLICT DO NOTHING")
    assert rows("SELECT site_id FROM public.site_lockdowns") == [[nil]]

    site = Repo.insert!(%Brando.Sites.Site{name: "Upgrade", key: "upgrade", languages: ["en"], default_language: "en"})
    Repo.insert_all(Brando.Sites.Lockdown, [%{site_id: site.id}, %{site_id: site.id}], on_conflict: :nothing)
    assert rows("SELECT site_id FROM public.site_lockdowns WHERE site_id IS NOT NULL") == [[site.id]]
    Repo.delete!(site)
    assert rows("SELECT site_id FROM public.site_lockdowns") == [[nil]]
    down(@template, version)
    refute table?("public", "site_lockdowns")
  end
end
