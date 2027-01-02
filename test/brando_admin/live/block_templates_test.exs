defmodule BrandoAdmin.BlockTemplatesTest do
  # The browser has the templates of a block from those of its module before it.
  # LiveView sends those of a loop again with each component that has one, and
  # takes any block for one like it, if nobody tells it otherwise.
  use Brando.LiveCase, async: true

  alias Brando.BlockFixtures
  alias Brando.ProposalFixtures, as: Fixtures
  alias BrandoAdmin.Components.Form.Block
  alias BrandoAdmin.Components.Form.Input.RenderVar
  alias Phoenix.Socket.Message
  alias Phoenix.Socket.Reply

  @refs ~w(text header picture video gallery svg map html)
  @vars ~w(string text boolean color select date image)

  setup c do
    page = Factory.insert(:page, creator: c.current_user, title: "Templates", uri: "templates")
    {:ok, page: page}
  end

  defp uid, do: Brando.Utils.generate_uid()

  # Blocks of a module, each with those refs and variables
  defp blocks(c, name, refs, vars, count) do
    code = Enum.map_join(refs, "<hr>", &"{% ref refs.#{&1} %}")
    options = for value <- ~w(one two), do: %{"label" => value, "value" => value}
    vars = for {type, n} <- Enum.with_index(vars), do: %{type: type, key: "v#{n}", label: "V", options: options}

    module =
      Fixtures.module!(c.current_user, name, code,
        refs: for(type <- refs, do: Fixtures.ref(type, %{type: type, data: %{}})),
        vars: vars
      )

    vars = for var <- vars, do: Map.new(var, fn {key, value} -> {to_string(key), value} end)

    for _ <- 1..count do
      refs = for type <- refs, do: %{"uid" => uid(), "name" => type, "data" => %{"type" => type, "data" => %{}}}
      %{"uid" => uid(), "module_id" => module.id, "refs" => in_order(refs), "vars" => in_order(vars)}
    end
  end

  defp in_order(rows), do: for({row, n} <- Enum.with_index(rows), do: Map.put(row, "sequence", n))

  # One of each module is there when the other two come
  test "a block that comes has no templates with it that the page has had", c do
    put_test_env(:blocks_in_turn, {2, 4})
    [wide, narrow] = [blocks(c, "All", @refs, @vars, 3), blocks(c, "Header", ["header"], ["string"], 3)]
    blocks = [wide, narrow] |> Enum.zip_with(& &1) |> List.flatten()
    for {block, n} <- Enum.with_index(blocks), do: BlockFixtures.insert_root!(c.current_user, c.page, n, block)
    conn = put_connect_params(c.conn, %{"brando_asks_for_blocks" => true})
    {view, _} = live_form(conn, "/admin/pages/update/#{c.page.id}")
    settle(view)

    :erlang.trace(browser(view), true, [:receive])

    view
    |> with_target("[phx-hook='Brando.BlockField']")
    |> render_hook("more_blocks", %{"to" => List.last(blocks)["uid"]})

    settle(view)
    :erlang.trace(browser(view), false, [:receive])

    modules = components(view)
    parts = for %{c: parts} <- patches(view), {cid, part} <- parts, do: {modules[cid], part}
    assert Enum.count(parts, fn {module, _} -> module == Block end) == 4
    assert Enum.count(parts, fn {module, _} -> module == RenderVar end) == 2 * (length(@vars) + 1)
    for {module, part} <- parts, do: assert({module, templates(part) -- [["", ""]]} == {module, []})
  end

  # Variables without a field on the page post what they hold with each letter
  test "a letter in a block sends none of the inputs it leaves as they are", c do
    [block] = blocks(c, "Carried", ["header"], ~w(string boolean), 1)
    vars = for {var, place} <- Enum.zip(block["vars"], ~w(config hidden)), do: Map.put(var, "placement", place)
    BlockFixtures.insert_root!(c.current_user, c.page, 0, %{block | "vars" => vars})
    {view, html} = live_form(c.conn, "/admin/pages/update/#{c.page.id}")
    form = "#entry_block_form-#{block["uid"]}"
    path = ~w(entry_block block refs 0 data data text)
    params = form_params(html, form)
    assert [%{"id" => _}, %{"id" => _}] = Map.values(params["entry_block"]["block"]["vars"])

    type = fn text ->
      event = params |> put_in(path, text) |> Map.put("_target", path)
      view |> element(form) |> render_change(event)
      settle(view)
    end

    # The first one marks the block as changed
    type.("A")
    :erlang.trace(browser(view), true, [:receive])
    type.("AB")
    :erlang.trace(browser(view), false, [:receive])

    sent = view |> patches() |> Enum.map_join(&Jason.encode!/1)
    assert sent =~ "AB"
    names = ~r/ name=\\"entry_block\[block\]([^"\\]*)/ |> Regex.scan(sent, capture: :all_but_first) |> List.flatten()
    assert for(name <- names, name =~ ~r/^\[vars|\[data\]\[_persistent_id/, do: name) == []
  end

  defp components(view) do
    {:ok, components} = Phoenix.LiveView.Debug.live_components(view.pid)
    for %{module: module, cid: cid} <- components, into: %{}, do: {cid, module}
  end

  defp browser(%{proxy: {_, _, pid}}), do: pid

  defp patches(%{proxy: {_, topic, pid}} = view) do
    receive do
      {:trace, ^pid, :receive, %Message{topic: ^topic, event: "diff", payload: diff}} -> [diff | patches(view)]
      {:trace, ^pid, :receive, %Reply{topic: ^topic, payload: %{diff: diff}}} -> [diff | patches(view)]
      {:trace, ^pid, :receive, _} -> patches(view)
    after
      0 -> []
    end
  end

  defp templates(%{} = diff) do
    Enum.flat_map(diff, fn
      {:p, templates} -> Map.values(templates)
      {:s, [_ | _] = template} -> [template]
      {_, part} -> templates(part)
    end)
  end

  defp templates([_, %{} = moved]), do: templates(moved)
  defp templates(_), do: []
end
