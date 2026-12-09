defmodule Brando.AI.WorkTranslationTest do
  # Translating a synchronized translation's open work units with the
  # configured model, for the form to fill in. The model is a stub.
  # Not async: Brando.AIStub.configure/0 sets Brando.AI in the application
  # environment for the node, and restores another test's value on exit.
  use ExUnit.Case, async: false

  alias Brando.AI.WorkTranslation

  setup do
    Brando.AIStub.configure()
    :ok
  end

  defp unit(key, kind, source, opts \\ []) do
    %{key: key, kind: kind, answerable: true, label: key, format: Keyword.get(opts, :format, "plain"), source: source}
    |> then(fn unit -> if opts[:current], do: Map.put(unit, :current, opts[:current]), else: unit end)
  end

  # The items the prompt sends, by id
  defp items(prompt) do
    [json] = Regex.run(~r/\{"items":.*\}/s, prompt)
    json |> Jason.decode!() |> Map.fetch!("items")
  end

  defp answer(fun) do
    Brando.AIStub.reply(fn prompt ->
      prompt |> items() |> Map.new(&{&1["n"], fun.(&1)}) |> Jason.encode!()
    end)
  end

  test "translates every unit and returns its text by key" do
    answer(fn item -> "EN " <> item["source"] end)

    units = [unit("title", "translate", "Tittel"), unit("subtitle", "translate", "Undertittel")]

    assert {:ok, %{texts: texts, problems: problems}} = WorkTranslation.translate(units, "no", "en")
    assert texts == %{"title" => "EN Tittel", "subtitle" => "EN Undertittel"}
    assert problems == %{}
  end

  test "a review unit sends the source and the translation, to be brought up to date" do
    test = self()

    Brando.AIStub.reply(fn prompt ->
      send(test, {:prompt, prompt})
      ~s({"1": "The new text"})
    end)

    units = [unit("title", "review", "Ny tekst", current: "The old text")]
    assert {:ok, %{texts: %{"title" => "The new text"}}} = WorkTranslation.translate(units, "no", "en")

    assert_received {:prompt, prompt}
    assert [%{"source" => "Ny tekst", "translation" => "The old text"}] = items(prompt)
    assert prompt =~ "up to date"
  end

  test "a review unit with the source's previous text sends it, and asks for the smallest change" do
    test = self()

    Brando.AIStub.reply(fn prompt ->
      send(test, {:prompt, prompt})
      ~s({"1": "The new text", "2": "Other"})
    end)

    review =
      "title"
      |> unit("review", "Ny tekst", current: "The old text")
      |> Map.put(:source_previous, "Gammel tekst")

    # Only a review's previous text is sent
    translate = "subtitle" |> unit("translate", "Annen") |> Map.put(:source_previous, "Ignored")

    assert {:ok, %{texts: %{"title" => "The new text"}}} = WorkTranslation.translate([review, translate], "no", "en")

    assert_received {:prompt, prompt}

    assert [
             %{"source" => "Ny tekst", "previous_source" => "Gammel tekst", "translation" => "The old text"},
             second
           ] = items(prompt)

    refute Map.has_key?(second, "previous_source")

    {system_prompt, _prompt} = WorkTranslation.prompt([{review, "1"}], "no", "en")
    assert system_prompt =~ "previous_source"
    assert system_prompt =~ "smallest change"
  end

  test "a unit whose reply lost the markup or a placeholder is not returned, with why" do
    answer(fn
      %{"source" => "<p>Hei</p>"} -> "Hello"
      %{"source" => "Hei {{ name }}"} -> "Hello name"
      item -> "EN " <> item["source"]
    end)

    units = [
      unit("body", "translate", "<p>Hei</p>", format: "html"),
      unit("greeting", "translate", "Hei {{ name }}"),
      unit("title", "translate", "Tittel")
    ]

    assert {:ok, %{texts: texts, problems: problems}} = WorkTranslation.translate(units, "no", "en")
    assert texts == %{"title" => "EN Tittel"}
    assert [%{code: "html_changed"}] = problems["body"]
    assert [%{code: "placeholders_changed"}] = problems["greeting"]
  end

  test "a unit the reply leaves out is a problem, not an empty text" do
    Brando.AIStub.reply(~s({"1": "Title"}))

    units = [unit("title", "translate", "Tittel"), unit("subtitle", "translate", "Undertittel")]

    assert {:ok, %{texts: %{"title" => "Title"}, problems: %{"subtitle" => [%{code: "missing"}]}}} =
             WorkTranslation.translate(units, "no", "en")
  end

  test "a reply in a code fence is read" do
    Brando.AIStub.reply(~s(```json\n{"1": "Title"}\n```))

    assert {:ok, %{texts: %{"title" => "Title"}}} =
             WorkTranslation.translate([unit("title", "translate", "Tittel")], "no", "en")
  end

  test "units without text, or not answerable, are not sent" do
    test = self()

    Brando.AIStub.reply(fn prompt ->
      send(test, {:prompt, prompt})
      ~s({"1": "Title"})
    end)

    units = [
      unit("title", "translate", "Tittel"),
      unit("empty", "translate", ""),
      %{key: "entry_blocks/x/identifiers", kind: "awaiting_translation", answerable: false, label: "x"}
    ]

    assert {:ok, %{texts: texts}} = WorkTranslation.translate(units, "no", "en")
    assert texts == %{"title" => "Title"}
    assert_received {:prompt, prompt}
    assert length(items(prompt)) == 1
  end

  test "long work goes in batches, and progress is reported per batch" do
    test = self()
    answer(fn item -> "EN " <> item["source"] end)

    units = for n <- 1..3, do: unit("t#{n}", "translate", String.duplicate("a", 5_000) <> "#{n}")

    progress = fn step -> send(test, {:progress, step}) end

    assert {:ok, %{texts: texts}} = WorkTranslation.translate(units, "no", "en", progress: progress, batch_chars: 6_000)
    assert map_size(texts) == 3
    assert_received {:progress, {0, 3}}
    assert_received {:progress, {1, 3}}
    assert_received {:progress, {3, 3}}
  end

  test "a failed call fails the whole run" do
    Brando.AIStub.reply(fn _prompt -> {:error, 500} end)
    assert {:error, _reason} = WorkTranslation.translate([unit("title", "translate", "Tittel")], "no", "en")
  end

  test "a reply that is not JSON fails the run" do
    Brando.AIStub.reply("Sorry, I can't")
    assert {:error, :invalid_response} = WorkTranslation.translate([unit("title", "translate", "Tittel")], "no", "en")
  end

  test "oversized texts stay whole and are reported, while in-budget siblings are sent" do
    test = self()

    Brando.AIStub.reply(fn prompt ->
      send(test, {:batch, items(prompt)})
      ~s({"1": "ok"})
    end)

    exact = unit("exact", "translate", "abcde")
    large = unit("large", "translate", "abcdef")
    html = unit("html", "translate", "<p>{{ user }}</p>", format: "html")
    review = unit("review", "review", "a", current: "bc") |> Map.put(:source_previous, "def")

    assert {:ok, %{texts: texts, problems: problems}} =
             WorkTranslation.translate([large, exact, html, review], "no", "en", batch_chars: 5)

    assert texts == %{"exact" => "ok"}
    assert Map.keys(problems) |> Enum.sort() == ["html", "large", "review"]

    for {key, [%{code: code, key: problem_key}]} <- problems do
      assert problem_key == key
      assert code == "too_long"
    end

    assert_received {:batch, [%{"source" => "abcde"}]}
    refute_received {:batch, _}
  end

  test "HTML and review units exactly at the limit retain all of their texts" do
    answer(& &1["source"])
    html = unit("html", "translate", "<b>x</b>", format: "html")
    review = unit("review", "review", "abc", current: "de") |> Map.put(:source_previous, "fgh")

    assert {:ok, %{texts: %{"html" => "<b>x</b>", "review" => "abc"}, problems: %{}}} =
             WorkTranslation.translate([html, review], "no", "en", batch_chars: 8)
  end
end
