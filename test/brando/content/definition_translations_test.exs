defmodule Brando.Content.DefinitionTranslationsTest do
  use ExUnit.Case, async: true

  alias Brando.Content.Definition.Writer
  alias Brando.Content.Definitions

  @texts ~S'''
  text "email", en: "Your email", no: "Din e-post"
  text "greeting", en: "Welcome to %{company}, %{name}!", no: "Hei %{name}, velkommen til %{company}, %{name}!"
  '''
  @code "{{ t.email }} {{ t.greeting | interpolate: name: entry.title, company: identity.name }}"

  defp write!(path, texts, code, extra \\ "") do
    file = Path.join(path, "newsletter.exs")

    File.write!(file, """
    defmodule Example.Newsletter do
      use Brando.Content.Definition
      uid "newsletter"
      name en: "Newsletter"
      namespace en: "Content"
      help_text en: "Sign up"
      class "newsletter"
      #{extra}
      translations do
        #{texts}
      end
      template :liquid, #{inspect(code)}
    end
    """)

    file
  end

  @tag :tmp_dir
  test "literal, compiled and exported definitions keep the same dictionary", %{tmp_dir: path} do
    file = write!(path, @texts, @code)
    assert {:ok, bundle} = Definitions.read(path)
    assert [%{"translations" => %{"email" => %{"no" => "Din e-post"}}}] = bundle["modules"]
    [{module, _}] = Code.compile_file(file)
    assert {:ok, ^bundle} = Definitions.from_modules([module], root: path)

    out = Path.join(path, "out")
    Writer.write!(bundle, out)
    assert {:ok, ^bundle} = Definitions.read(out)
    [exported] = Path.wildcard(Path.join(out, "**/*.exs"))
    [{compiled, _}] = Code.compile_file(exported)
    assert {:ok, ^bundle} = Definitions.from_modules([compiled], root: out)
  end

  @tag :tmp_dir
  test "rejects duplicates before conversion to maps and identifies the key and language", %{tmp_dir: path} do
    for {texts, reason} <- [
          {@texts <> @texts, "duplicate translation key"},
          {~s(text "email", no: "A", en: "B", no: "C"), "duplicate language no"},
          {~s(text "email", en: "B"), "missing translation for no"},
          {~s(text "email", en: "B", no: "  "), "[no]"},
          {~s(text "email", en: "%{name}", no: "%{navn}"), "inconsistent placeholders for no"}
        ] do
      write!(path, texts, "{{ t.email }}")
      assert {:error, message} = Definitions.read(path)
      assert message =~ ~s(newsletter.exs: module "newsletter" translation "email")
      assert message =~ reason
    end
  end

  @tag :tmp_dir
  test "validates direct Liquid references wherever they occur", %{tmp_dir: path} do
    for {code, error} <- [
          {"{% if entry.title %}{{ t.absent }}{% endif %}", ~s("absent": unknown translation key)},
          {"{% echo t.greeting %}", "missing interpolation arguments: company, name"},
          {"{% assign x = t.greeting | interpolate: name: entry.title %}", "missing interpolation arguments: company"},
          {"{{ t.greeting | interpolate: name: entry.title, name: 'Ada' }}", "duplicate interpolation argument name"},
          {"{{ t.greeting | interpolate: entry.title, identity.name }}", "interpolate expects named arguments"},
          {"{{ t['missing'] }}", ~s("missing": unknown translation key)},
          {"{{ t.greeting | interpolate: company: t.unknown, name: entry.title }}",
           ~s("unknown": unknown translation key)}
        ] do
      write!(path, @texts, code)
      assert {:error, message} = Definitions.read(path)
      assert message =~ error
    end

    write!(path, @texts, "{% raw %}{{ t.absent }}{% endraw %} {{ 't.unknown' }} {% t no 'Hei' %}")
    assert {:ok, _} = Definitions.read(path)
  end

  @tag :tmp_dir
  test "compiled declarations retain duplicate languages for validation", %{tmp_dir: path} do
    file = write!(path, ~s(text "email", en: "A", no: "B", en: "C"), "{{ t.email }}")
    File.write!(file, String.replace(File.read!(file), "Example.Newsletter", "Example.DuplicateLanguage"))
    [{module, _}] = Code.compile_file(file)
    assert {:error, message} = Definitions.from_modules([module], root: path)
    assert message =~ ~s(module "newsletter" translation "email": duplicate language en)
  end

  test "an admin edit cannot introduce a t variable into a translated module" do
    module = %Brando.Content.Module{translations: %{"email" => %{"en" => "Email"}}, vars: []}
    params = %{vars: [%{key: "t", type: :string, label: "Title"}]}
    changeset = Brando.Content.Module.changeset(module, params, :system)
    assert {message, _} = changeset.errors[:vars]
    assert message =~ "variable named t"
  end

  @tag :tmp_dir
  test "an existing local assignment or loop variable called t remains local", %{tmp_dir: path} do
    for code <- ["{% assign t = entry %}{{ t.title }}", "{% for t in entries %}{{ t.title }}{% endfor %}"] do
      write!(path, "", code)
      assert {:ok, _} = Definitions.read(path)
    end

    write!(path, "", "{{ t.absent }}")
    assert {:error, message} = Definitions.read(path)
    assert message =~ ~s("absent": unknown translation key)
  end

  @tag :tmp_dir
  test "a var called t still works, but cannot share a module with translations", %{tmp_dir: path} do
    vars = ~s(vars do\n var :t, :string do\n label "Title"\n end\nend)
    write!(path, "", "{{ t }} {{ t.size }}", vars)
    assert {:ok, _} = Definitions.read(path)
    write!(path, @texts, @code, vars)
    assert {:error, message} = Definitions.read(path)
    assert message =~ ~s(newsletter: translations conflict with variable "t")
  end
end
