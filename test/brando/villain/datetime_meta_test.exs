defmodule Brando.Villain.DatetimeMetaTest do
  # A selection datasource's `datetime` meta field holds what the date and
  # time picker wrote, an ISO 8601 date and time in UTC. A field that was
  # filled before it had that picker holds a date alone. A module template
  # gets either as stored through `entries_with_meta`, and the `date` filter
  # formats both.
  use ExUnit.Case, async: true
  use Brando.ConnCase

  alias Brando.Content
  alias Brando.Content.Block
  alias Brando.Content.BlockIdentifier
  alias Brando.Factory
  alias Brando.Pages.Page
  alias Brando.Utils
  alias Brando.Villain

  defmodule Datasources do
    use Brando.Blueprint,
      application: "BrandoIntegration",
      domain: "Tests",
      schema: "DatetimeMetaDatasource",
      singular: "datetime_meta_datasource",
      plural: "datetime_meta_datasources",
      gettext_module: Brando.Gettext

    datasources do
      datasource :dated_pages do
        type :selection
        list fn _, language, _ -> Content.list_identifiers([Page], %{language: language}) end
        get fn identifiers -> {:ok, Enum.map(identifiers, &Brando.Repo.get!(Page, &1.entry_id))} end
        meta :starts_at, :datetime, label: "Starts"
      end
    end
  end

  setup do
    user = Factory.insert(:random_user)
    page = Factory.insert(:page, creator: user)
    {:ok, identifier} = Content.create_identifier(Page, page)
    {:ok, %{user: user, page: page, identifier: identifier}}
  end

  defp render(c, code, value, type \\ :liquid) do
    params =
      Factory.params_for(:module, %{
        type: type,
        code: code,
        datasource: true,
        datasource_type: :selection,
        datasource_module: inspect(Datasources),
        datasource_query: "dated_pages"
      })

    {:ok, module} = Content.create_module(params, c.user)

    block = %Block{
      type: :module,
      active: true,
      module_id: module.id,
      uid: Utils.generate_uid(),
      vars: [],
      refs: [],
      block_identifiers: [%BlockIdentifier{identifier_id: c.identifier.id, sequence: 0}],
      identifier_metas: %{"#{inspect(Page)}_#{c.page.id}" => %{"starts_at" => value}}
    }

    Villain.parse([%{block: block}], %Page{title: "T", language: :en})
  end

  @each ~s({% for item in entries_with_meta %})

  test "a Liquid template gets the stored value", c do
    code = ~s(#{@each}<p>{{ item.meta.starts_at }}</p>{% endfor %})

    assert render(c, code, "2026-12-01T09:30:00.000Z") =~ "<p>2026-12-01T09:30:00.000Z</p>"
    assert render(c, code, "2026-12-01") =~ "<p>2026-12-01</p>"
  end

  test "a HEEx template gets the stored value", c do
    code = ~S(<p :for={item <- @entries_with_meta}>{item.meta["starts_at"]}</p>)

    assert render(c, code, "2026-12-01T09:30:00.000Z", :heex) =~ "<p>2026-12-01T09:30:00.000Z</p>"
  end

  test "the date filter formats a date and time in the site's time zone", c do
    code = ~s(#{@each}<p>{{ item.meta.starts_at | date: "%d.%m.%Y %H:%M" }}</p>{% endfor %})
    assert render(c, code, "2026-12-01T09:30:00.000Z") =~ "<p>01.12.2026 10:30</p>"

    code = ~s(#{@each}<p>{{ item.meta.starts_at | date: "%d.%m.%Y %H:%M", "no" }}</p>{% endfor %})
    assert render(c, code, "2026-12-01T09:30:00.000Z") =~ "<p>01.12.2026 10:30</p>"
  end

  test "the date filter formats a date alone", c do
    code = ~s(#{@each}<p>{{ item.meta.starts_at | date: "%d.%m.%Y" }}</p>{% endfor %})
    assert render(c, code, "2026-12-01") =~ "<p>01.12.2026</p>"

    code = ~s(#{@each}<p>{{ item.meta.starts_at | date: "%d.%m.%Y", "no" }}</p>{% endfor %})
    assert render(c, code, "2026-12-01") =~ "<p>01.12.2026</p>"
  end
end
