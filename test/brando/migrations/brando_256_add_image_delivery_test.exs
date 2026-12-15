defmodule Brando.Migrations.Brando256AddImageDeliveryTest do
  # Not async: takes a DDL lock on public.images until the sandbox rolls back.
  use Brando.ConnCase, async: false
  import Brando.MigrationTemplates

  @template "brando_256_add_image_delivery.exs"
  @tenant "tenant_delivery_staging"

  test "adds the nullable manifest in every environment, including upgraded archives" do
    query!("ALTER TABLE public.images DROP COLUMN delivery")
    create_environment(@tenant, ["images"])
    version = up(@template)
    up(@template)
    for prefix <- ["public", @tenant], do: assert("delivery" in columns(prefix, "images"))
    down(@template, version)
    for prefix <- ["public", @tenant], do: refute("delivery" in columns(prefix, "images"))
  end
end
