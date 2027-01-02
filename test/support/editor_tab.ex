defmodule Brando.Test.EditorTab do
  @moduledoc """
  A browser tab with an entry's form: its LiveView, and the script of the page that
  holds what is typed until the server says it is stored, run in Node on what the
  LiveView has rendered (`editor_tab.mjs`).

  The page hears what the server tells it in `hear/1`, and sends what its script has to
  say. It follows a navigation, and an address that is patched. A tab that loses its
  connection (`lose/2`) goes on taking what is typed, and `return/1` brings it back as
  LiveView does: a new process, the form as the page has it, and what the script holds.

  Without `script: false`, it takes Node on the path.
  """

  import Brando.LiveCase, only: [cid_of: 2, form_params: 2, kill_live: 1, live_form: 3, recovery_params: 2]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest, except: [form: 2, form: 3]

  alias Brando.Test.FormRows
  alias BrandoAdmin.Components.Form.WorkingCopy
  alias Phoenix.LiveViewTest.View
  alias Yex.Doc
  alias Yex.Text

  @endpoint Brando.endpoint()
  @script Path.expand("editor_tab.mjs", __DIR__)

  # `told`: the alerts its editor has got. `text`: the shared text they type in
  # (`come_to/3`), and `answer` what it waits for, of what was typed there (`late/2`)
  defstruct [:conn, :name, :form, :path, :view, :port, :html, :text, :answer] ++
              [online?: true, waiting?: false, in_turn?: false, sent: [], told: []]

  @type t :: %__MODULE__{}

  @doc """
  Opens the page at `path`, with the form `form`, in the browser tab `name`. Of the
  processes with one name, the newest is the tab.

  With `in_turn: true` it asks for the blocks that come after an entry's first ones, as the
  script does: when its editor goes to one (`reach/2`), or it is read (`document/1`).
  """
  @spec open(Plug.Conn.t(), String.t(), String.t(), term(), keyword()) :: t()
  def open(conn, name, form, path, opts \\ []) do
    # A page's process that ends, as when it is sent on, takes the client it has in this
    # test with it, and that takes the test
    Process.flag(:trap_exit, true)
    tab = visit(%__MODULE__{conn: conn, name: name, form: form, path: path, in_turn?: opts[:in_turn] == true})
    if Keyword.get(opts, :script, true), do: tab |> run() |> script(:open, path: tab.path, page: page(tab)), else: tab
  end

  defp run(tab) do
    node = System.find_executable("node") || raise "the form's script runs in Node, which isn't installed"
    options = [:binary, :exit_status, packet: 4, args: ["--no-warnings", @script]]
    %{tab | port: Port.open({:spawn_executable, node}, options)}
  end

  # One that is `back?` after a lost connection had all its blocks (`Form.Tabs`)
  defp visit(tab, back? \\ false) do
    params = %{"brando_tab" => to_string(tab.name), "brando_tab_seq" => System.unique_integer([:monotonic, :positive])}
    params = Map.put(params, "brando_asks_for_blocks", tab.in_turn? and not back?)
    {view, html} = tab.conn |> put_connect_params(params) |> live_form(tab.path, tab.form)
    %{tab | view: view, html: html, online?: true, path: address(view) || tab.path}
  end

  # A page can be on another address once it is there. The browser gets that with the
  # answer to its join, where LiveViewTest says nothing of it.
  defp address(view) do
    case Process.info(view.pid, {:dictionary, {WorkingCopy, :uri}}) do
      {_key, uri} when is_binary(uri) ->
        uri = URI.parse(uri)
        URI.to_string(%URI{path: uri.path, query: uri.query})

      _gone ->
        nil
    end
  end

  @doc "The page is closed, or left for another. The server can be long in noticing (`:unnoticed`): then its process is there."
  @spec close(t(), :noticed | :unnoticed) :: :ok
  def close(tab, server \\ :noticed) do
    if tab.port, do: Port.close(tab.port)
    if server == :noticed and tab.online?, do: kill_live(tab.view)
    :ok
  end

  @doc "The connection is lost. The process is gone with it, or stays until the server notices (`:unnoticed`)."
  @spec lose(t(), :noticed | :unnoticed) :: t()
  def lose(tab, server) do
    tab = tab |> draw() |> script(:offline)
    if server == :noticed, do: kill_live(tab.view)
    %{tab | online?: false, text: nil}
  end

  @doc "The page is back, with the inputs `typed`, `%{path => value}`, that it has been given meanwhile."
  @spec return(t(), map()) :: t()
  def return(%{html: html} = tab, typed) do
    form =
      Enum.reduce(typed, recovery_params(html, "##{tab.form}_form"), fn {path, value}, form ->
        put_in(form, path, value)
      end)

    path = tab.path
    tab = visit(tab, true)
    push(tab, "recover_form", form)
    # Another page than the one it was without a connection, also where it is as it opened
    tab = %{tab | html: nil} |> draw() |> script(:online)
    if tab.path == path, do: tab, else: patched(tab, tab.path)
  end

  @doc "Its editor goes to the block `uid`: those before it that wait are drawn with it."
  @spec reach(t(), String.t()) :: t()
  def reach(%{online?: true, in_turn?: true} = tab, uid) do
    if has_element?(tab.view, "[data-uid='#{uid}'] > [data-block-waits]"), do: ask_for_blocks(tab, uid)
    draw(tab)
  end

  def reach(tab, _uid), do: tab

  defp ask_for_blocks(tab, uid),
    do: tab.view |> with_target("[phx-hook='Brando.BlockField']") |> render_hook("more_blocks", %{"to" => uid})

  @doc "The HTML of the page, parsed, with every block. Offline it is as it was drawn last."
  def document(tab) do
    if tab.online? and tab.in_turn?, do: reach_last(tab)
    parsed(tab)
  end

  defp parsed(%{view: view} = tab) do
    html = html(tab)

    case Process.get({__MODULE__, view.pid}) do
      {^html, document} ->
        document

      _ ->
        document = Floki.parse_document!(html)
        Process.put({__MODULE__, view.pid}, {html, document})
        document
    end
  end

  # Not one that has been sent on
  defp reach_last(%{view: view} = tab) do
    if not sent_on?(tab) and Process.alive?(view.pid) do
      waiting =
        tab |> parsed() |> Floki.find(".entry-block") |> Enum.filter(&(Floki.find(&1, "[data-block-waits]") != []))

      with [uid | _] <- waiting |> Enum.reverse() |> Floki.attribute("data-uid"), do: ask_for_blocks(tab, uid)
    end
  catch
    :exit, reason -> if not sent_on?(tab), do: exit(reason)
  end

  @doc "Waits until the page has done what it was sent."
  @spec settle(t()) :: :ok
  def settle(tab), do: Enum.each(1..2, fn _time -> html(tab) end)

  defp html(%{online?: false, html: html}), do: html

  defp html(%{view: view, html: html} = tab) do
    case render(view) do
      {:error, _sent_on} = answer ->
        sent_on(tab, answer)
        html

      html ->
        html
    end
  catch
    # Until `hear/1` follows a page that has been sent on, it is as it was drawn last
    :exit, reason -> if sent_on?(tab), do: html, else: exit(reason)
  end

  # Asked just as the page ends, LiveViewTest says only in its answer where it is sent
  defp sent_on(%{view: %View{proxy: {ref, topic, _pid}}} = tab, {:error, {kind, %{to: _to} = opts}})
       when kind in [:redirect, :live_redirect],
       do: if(not sent_on?(tab), do: send(self(), {ref, {:redirect, topic, opts}}))

  defp sent_on(_tab, _answer), do: :ok

  defp sent_on?(%{view: %View{proxy: {ref, _topic, _pid}}}) do
    {:messages, messages} = Process.info(self(), :messages)
    Enum.any?(messages, &match?({^ref, {:redirect, _topic, _to}}, &1))
  end

  @doc """
  Types `value` in the input at `path` (as the form's params have it) of the form with
  the ID `form`. LiveView sends the form, as it is drawn with the one value changed.
  With `behind: true` the page hasn't drawn what came since `hear/1` (`late/2`). With
  `shared: true` it is the text that its editor came to (`come_to/3`). With `waits: true`
  the page waits for a pause in it, and has sent nothing (`pause/1`).
  """
  def type(tab, form, path, value, opts \\ []) do
    input = [form: form, name: name(path)]
    tab = if opts[:shared], do: tab, else: %{tab | text: nil}
    tab = if tab.port && tab.online? && !opts[:behind], do: draw(tab), else: tab
    document = if tab.online? && !opts[:behind], do: parsed(tab), else: tab.html

    if opts[:waits],
      do: script(tab, :type, [value: value] ++ input),
      else: typed(tab, input, path, value, document, opts[:behind])
  end

  @doc """
  Types `more` at the end of the input that was typed in last, where it is by now: it keeps
  its text, and its element, while the page is drawn around it. Returns what is in it with
  the tab, or nil when it is gone.
  """
  @spec type_on(t(), String.t(), keyword()) :: {String.t(), t()} | nil
  def type_on(tab, more, opts \\ []) do
    {%{"input" => input}, tab} = tab |> draw() |> command(:focused, [])

    with %{"form" => form, "name" => name, "value" => value} <- input do
      value =
        if String.ends_with?(value, "</p>"), do: String.replace_suffix(value, "</p>", more <> "</p>"), else: value <> more

      {value, type(tab, form, path(name), value, [shared: tab.text != nil] ++ opts)}
    end
  end

  @doc "They type no more for a while, and the input goes as it is, by the name it has by now. Returns as `type_on/2`."
  @spec pause(t()) :: {String.t(), t()} | nil
  def pause(tab) do
    {%{"input" => input}, tab} = tab |> draw() |> command(:focused, [])

    with %{"form" => form, "name" => name, "value" => value} <- input,
         do: {value, send_input(tab, [form: form, name: name], path(name), value, parsed(tab), false)}
  end

  defp typed(%{online?: false} = tab, input, _path, value, _document, _behind?),
    do: script(tab, :type, [value: value] ++ input)

  defp typed(%{text: %{} = text} = tab, [form: form, name: _name] = input, path, value, _document, behind?) do
    {%{"push" => push}, tab} = tab |> script(:type, [value: value] ++ input) |> command(:share, input)
    shared = Doc.get_text(text.doc, text.name)
    Text.delete(shared, 0, Text.length(shared))
    Text.insert(shared, 0, value)
    update = Base.encode64(Yex.encode_state_as_update!(text.doc))
    params = %{"path" => path, "rows" => text.rows, "name" => text.name, "update" => update, "push" => push}

    # The page hears whether the server had a place for it
    target = with_target(tab.view, cid(tab, "##{form}"))
    send = fn -> render_hook(target, "shared_text", params) end
    if behind?, do: %{tab | answer: Task.async(send)}, else: tap(tab, fn _ -> send.() end)
  end

  defp typed(tab, input, path, value, document, behind?) do
    tab = if tab.port, do: script(tab, :type, [value: value] ++ input), else: tab
    send_input(tab, input, path, value, document, behind?)
  end

  defp send_input(tab, [form: form, name: _name] = input, path, value, document, behind?) do
    params = document |> form_params("##{form}") |> put_in(path, value)
    # Of an entry's rows, the one that is typed in (`assets/src/hooks/Form/oneInput.js`)
    params = if form == tab.form <> "_form", do: FormRows.one_input(params, path), else: params
    params = Map.put(params, "_target", path)

    {added, tab} = if tab.port, do: command(tab, :push, input), else: {%{}, tab}
    params = Map.merge(params, added["form"] || %{})
    if behind?, do: push_drawn(tab, form, params), else: tab.view |> element("##{form}") |> render_change(params)
    tab
  end

  # To the component the page was drawn with, as LiveView does
  defp push_drawn(%{view: view, html: html}, form, params) do
    drawn = html |> Floki.parse_document!() |> Floki.find("##{form}")
    [[event], [cid]] = for name <- ["phx-change", "phx-target"], do: Floki.attribute(drawn, name)

    payload = %{"type" => "form", "event" => event, "value" => Plug.Conn.Query.encode(params)}
    payload = Map.put(payload, "cid", String.to_integer(cid))
    send(view.pid, %Phoenix.Socket.Message{topic: "lv:" <> view.id, event: "event", payload: payload})
  end

  @doc """
  Has the page type, in `fun`, before it is sent what came in `fun` before that: the server
  has both in that order. A block that is taken out has its component until the page has
  drawn that, where LiveViewTest would end it at once.
  """
  @spec late(t(), (-> result)) :: result when result: term()
  def late(%{view: view}, fun) do
    :sys.suspend(view.pid)
    fun.()
  after
    :sys.resume(view.pid)
  end

  @doc "Its editor clicks somewhere, and is out of the input they typed in."
  @spec blur(t()) :: t()
  def blur(%{port: nil} = tab), do: tab

  def blur(%{text: nil, online?: true} = tab) do
    {%{"input" => input}, tab} = tab |> draw() |> command(:change, [])

    with %{"form" => form, "name" => name, "value" => value} <- input do
      send_input(tab, [form: form, name: name], path(name), value, parsed(tab), false)
    end

    script(tab, :blur)
  end

  def blur(tab), do: script(%{tab | text: nil}, :blur)

  @doc """
  Its editor comes to the text at `path` in the block with the form `form`, which they share
  with whoever else is in it (`Presence/textSession.js`): what they type there goes as a
  change of it. A text that can't be shared is as any other input.
  """
  @spec come_to(t(), String.t(), [String.t()]) :: t()
  def come_to(%{view: %View{proxy: {ref, _topic, _pid}}} = tab, form, path) do
    {%{"rows" => rows}, tab} = tab |> draw() |> command(:rows, form: form, name: name(path))
    push(tab, "shared_text", %{"path" => path, "rows" => rows, "bind" => true}, "##{form}")

    receive do
      {^ref, {:reply, %{name: name, snapshot: snapshot}}} ->
        doc = Doc.new()
        :ok = Yex.apply_update(doc, Base.decode64!(snapshot))
        %{tab | text: %{rows: rows, name: name, doc: doc}}

      {^ref, {:reply, %{error: true}}} ->
        %{tab | text: nil}
    after
      1_000 -> raise "the server didn't answer who came to a text"
    end
  end

  @doc "What its page shows in an input, which is not what the server has drawn while its editor is in it."
  @spec value(t(), String.t(), [String.t()]) :: String.t()
  def value(tab, form, path), do: tab |> command(:show, form: form, name: name(path)) |> elem(0) |> Map.fetch!("value")

  defp name([root | path]), do: root <> Enum.map_join(path, &"[#{&1}]")
  defp path(name), do: String.split(name, ["[", "]"], trim: true)

  @doc "Pushes an event to the component with `selector`, the form's own without one."
  def push(tab, event, params, selector \\ nil) do
    answer = tab.view |> with_target(cid(tab, selector || "##{tab.form}-el")) |> render_hook(event, params)
    sent_on(tab, answer)
    answer
  end

  defp cid(%{view: view}, selector) do
    key = {__MODULE__, view.pid, selector}
    Process.get(key) || tap(cid_of(view, selector), &Process.put(key, &1))
  end

  @doc """
  The page hears what the server has told it, and sends what its script has to say.
  Returns whether there was anything of either, and the tab where it is by now.
  """
  @spec hear(t()) :: {boolean(), t()}
  def hear(%{online?: false} = tab), do: {false, tab}

  def hear(%{answer: %Task{} = answer} = tab) do
    Task.await(answer)
    hear(%{tab | answer: nil})
  end

  def hear(tab) do
    # Where it has been sent first: its process is gone then
    {sent?, tab} = listen(tab, false)
    html(tab)
    {heard?, tab} = listen(tab, sent?)
    tab = if tab.port, do: draw(tab), else: tab
    for sent <- tab.sent, do: push(tab, "unstored", sent)
    {heard? or tab.sent != [], %{tab | sent: []}}
  end

  defp listen(%{view: %View{proxy: {ref, _topic, _pid}}} = tab, heard?) do
    receive do
      {^ref, {:push_event, "b:recovery", event}} when tab.port != nil ->
        tab |> script(:tell, event: event) |> listen(true)

      {^ref, {:push_event, "b:text", %{name: name, update: update}}} when tab.text.name == name ->
        :ok = Yex.apply_update(tab.text.doc, Base.decode64!(update))
        value = tab.text.doc |> Doc.get_text(name) |> Text.to_string()
        tab |> script(:merged, value: value) |> listen(true)

      {^ref, {:reply, %{error: true}}} when tab.text != nil ->
        %{tab | text: nil} |> script(:sentBack) |> listen(true)

      {^ref, {:push_event, "b:alert", %{message: message}}} ->
        listen(%{tab | told: [message | tab.told]}, true)

      {^ref, {:patch, _topic, %{to: to}}} ->
        tab |> patched(to) |> listen(true)

      {^ref, {:redirect, _topic, %{to: to}}} ->
        tab |> followed(to) |> listen(true)

      {^ref, _other} ->
        listen(tab, heard?)
    after
      0 -> {heard?, tab}
    end
  end

  defp patched(tab, to) do
    tab = %{tab | path: to}
    if tab.port, do: script(tab, :patch, path: to), else: tab
  end

  # In the same document: the script goes on with what it has in memory
  defp followed(tab, to) do
    tab = visit(%{tab | path: to})
    if tab.port, do: script(tab, :open, path: tab.path, page: page(tab)), else: tab
  end

  ## The script

  # The page is as the server has drawn it
  defp draw(tab) do
    html = html(tab)
    if html == tab.html, do: tab, else: script(%{tab | html: html}, :draw, page: page(tab))
  end

  defp script(tab, name, args \\ []), do: tab |> command(name, args) |> elem(1)

  defp command(%{port: port} = tab, name, args) do
    Port.command(port, Jason.encode!(Map.new([do: name] ++ args)))

    receive do
      {^port, {:data, reply}} ->
        case Jason.decode!(reply) do
          %{"error" => error} -> raise "the page's script failed: " <> error
          reply -> {reply, %{tab | waiting?: reply["waiting"], sent: tab.sent ++ reply["sent"]}}
        end

      {^port, {:exit_status, status}} ->
        raise "the page's script ended with #{status}"
    after
      10_000 -> raise "the page's script didn't answer"
    end
  end

  # What the script reads of the DOM: the form's element, and the forms with their inputs
  defp page(tab) do
    document = parsed(tab)
    [{_, attrs, _}] = Floki.find(document, "##{tab.form}-el")

    blocks =
      for {_, holder, _} = element <- Floki.find(document, "[data-block-field]"),
          form <- Floki.find(element, "form[phx-change=validate_block][id]"),
          do: form(form, Map.new(holder)["data-block-field"])

    %{attrs: Map.new(attrs), forms: Enum.map(Floki.find(document, "##{tab.form}_form"), &form(&1, nil)) ++ blocks}
  end

  defp form({_, attrs, _} = form, field) do
    rows =
      for {_, attrs, _} = row <- Floki.find(form, "[data-row-key]"),
          name <- row |> Floki.find("[name]") |> Floki.attribute("name") |> Enum.uniq(),
          reduce: %{},
          do: (rows -> Map.update(rows, name, [Map.new(attrs)], &(&1 ++ [Map.new(attrs)])))

    {inputs, _numbers} =
      form
      |> inputs_in(nil)
      |> Enum.map_reduce(%{}, fn {input, id, around}, numbers ->
        number = Map.get(numbers, around, 0)
        its = %{field: field, rows: rows[input.name] || [], element: id || "#{number} in #{around}"}
        {Map.merge(input, its), Map.put(numbers, around, number + 1)}
      end)

    %{attrs: Map.new(attrs), inputs: inputs}
  end

  # LiveView goes on with an element by its ID. One without goes by its place in the one
  # around it that has an ID.
  defp inputs_in({tag, attrs, children}, around) do
    attrs = Map.new(attrs)
    id = attrs["id"]
    own = if tag in ~w(input textarea) and attrs["name"], do: [{input(tag, attrs, children), id, around}], else: []
    own ++ Enum.flat_map(children, &inputs_in(&1, id || around))
  end

  defp inputs_in(_text, _around), do: []

  defp input(tag, attrs, children) do
    textarea? = tag == "textarea"
    # A block's description is a text in its settings, and tests type in it without opening those
    settings? = String.ends_with?(attrs["name"], "[block][description]")

    %{
      name: attrs["name"],
      value: if(textarea?, do: Floki.text(children), else: attrs["value"] || ""),
      type: if(textarea?, do: tag, else: (!settings? && attrs["type"]) || "text"),
      rich: (attrs["class"] || "") =~ "tiptap-text",
      checked: is_map_key(attrs, "checked"),
      own: is_map_key(attrs, "phx-change")
    }
  end
end
