defmodule Brando.AITest do
  # Not async: a test sets :req_llm's openai_api_key for the node, where
  # Brando.AI looks a provider key up last
  use ExUnit.Case, async: false

  import Brando.Test.Support, only: [put_test_env: 2]

  defmodule TraitConfiguredMetaSchema do
    def __traits__ do
      [
        {Brando.Trait.Meta,
         [
           ai_prompts: [
             meta_description: [prompt: "Trait configured meta prompt", context: [:title, :blocks]]
           ]
         ]}
      ]
    end
  end

  # `ai:`, the name of `ai_prompts:` before 0.55
  defmodule TraitDeprecatedMetaSchema do
    def __traits__ do
      [{Brando.Trait.Meta, [ai: [meta_description: [prompt: "Deprecated trait prompt"]]]}]
    end
  end

  defmodule TraitUnconfiguredMetaSchema do
    def __traits__ do
      [
        {Brando.Trait.Meta, []}
      ]
    end
  end

  setup do
    original_req_llm_openai_key = Application.get_env(:req_llm, :openai_api_key)
    on_exit(fn -> restore_env(:req_llm, :openai_api_key, original_req_llm_openai_key) end)
  end

  test "configured?/1 uses configured default model when field opts omit model" do
    put_test_env(Brando.AI,
      default_model: "openai:gpt-4o-mini",
      providers: [openai: [api_key: "test-openai-key"]]
    )

    assert Brando.AI.configured?(prompt: "Generate a short summary")
  end

  test "configured?/1 falls back to req_llm provider key lookup" do
    put_test_env(Brando.AI, default_model: "openai:gpt-4o-mini")
    Application.put_env(:req_llm, :openai_api_key, "test-openai-key-from-req-llm")

    assert Brando.AI.configured?(prompt: "Generate a short summary")
  end

  test "configured?/1 returns false when neither field opts nor config provides a model" do
    put_test_env(Brando.AI, providers: [openai: [api_key: "test-openai-key"]])

    refute Brando.AI.configured?(prompt: "Generate a short summary")
  end

  test "field_ai_opts/2 returns trait-declared config for page meta fields" do
    meta_description_opts = Brando.AI.field_ai_opts(Brando.Pages.Page, :meta_description)
    meta_title_opts = Brando.AI.field_ai_opts(Brando.Pages.Page, :meta_title)

    assert meta_description_opts[:context] == [:title, :blocks, :language]
    assert meta_description_opts[:prompt] =~ "CMS language code"
    assert meta_description_opts[:prompt] =~ "140-155"

    assert meta_title_opts[:context] == [:title, :blocks, :language]
    assert meta_title_opts[:prompt] =~ "CMS language code"
    assert meta_title_opts[:prompt] =~ "50-60"
  end

  test "field_ai_opts/2 uses trait-declared ai config before app config fallbacks" do
    put_test_env(Brando.AI,
      prompts: [
        meta_description: [prompt: "General field prompt"]
      ]
    )

    assert Brando.AI.field_ai_opts(TraitConfiguredMetaSchema, :meta_description) == [
             prompt: "Trait configured meta prompt",
             context: [:title, :blocks]
           ]
  end

  test "field_ai_opts/2 uses the site's prompts when the trait has none" do
    put_test_env(Brando.AI,
      prompts: [
        meta_description: [prompt: "General field prompt"]
      ]
    )

    assert Brando.AI.field_ai_opts(TraitUnconfiguredMetaSchema, :meta_description) == [
             prompt: "General field prompt"
           ]
  end

  test "field_ai_opts/1 uses the site's prompts when no schema is provided" do
    put_test_env(Brando.AI,
      prompts: [
        meta_description: [prompt: "General field prompt"]
      ]
    )

    assert Brando.AI.field_ai_opts(:meta_description) == [prompt: "General field prompt"]
  end

  describe "the site prompt names before 0.55" do
    test "fields: still works, warns at boot with prompts:, and keeps its options out of the warning" do
      put_test_env(Brando.AI,
        fields: [meta_description: [prompt: "Old site prompt", api_key: "sk-secret"], alt: [model: :image]]
      )

      assert Brando.AI.field_ai_opts(:meta_description) == [prompt: "Old site prompt", api_key: "sk-secret"]

      assert [message] = Brando.AI.deprecations()
      assert message =~ "config :brando, Brando.AI, fields: is deprecated"
      assert message =~ "prompts: [meta_description: [...], alt: [...]]"
      refute message =~ "sk-secret"
    end

    test "prompts: wins over fields:, which the warning says to remove" do
      put_test_env(Brando.AI,
        prompts: [meta_description: [prompt: "New"]],
        fields: [meta_description: [prompt: "Old"]]
      )

      assert Brando.AI.field_ai_opts(:meta_description) == [prompt: "New"]
      assert [message] = Brando.AI.deprecations()
      assert message =~ "`prompts:` is set, so `fields:` is ignored. Remove it."
    end

    test "prompts: alone warns about nothing" do
      put_test_env(Brando.AI, prompts: [alt: [model: :image]])
      assert Brando.AI.deprecations() == []
    end

    test "trait :meta, ai: still gives the meta fields their prompts" do
      assert Brando.AI.field_ai_opts(TraitDeprecatedMetaSchema, :meta_description) == [prompt: "Deprecated trait prompt"]
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)

  describe "named models" do
    test "a job's name picks its model, and an unnamed or unknown one the default" do
      put_test_env(Brando.AI,
        models: [default: "anthropic:claude-opus-5-5", image: "anthropic:claude-haiku-4-5"]
      )

      assert Brando.AI.model_spec([]) == "anthropic:claude-opus-5-5"
      assert Brando.AI.model_spec(model: :image) == "anthropic:claude-haiku-4-5"
      assert Brando.AI.model_spec(model: :nonexistent) == "anthropic:claude-opus-5-5"
      assert Brando.AI.model_spec(model: "openai:gpt-4o-mini") == "openai:gpt-4o-mini"
    end

    test "default_model still sets the default, and an image job falls back to it" do
      put_test_env(Brando.AI, default_model: "anthropic:claude-opus-5-5")

      assert Brando.AI.model_spec([]) == "anthropic:claude-opus-5-5"
      assert Brando.AI.model_spec(model: :image) == "anthropic:claude-opus-5-5"
    end

    test "alt text asks for the image model" do
      put_test_env(Brando.AI,
        models: [default: "anthropic:claude-opus-5-5", image: "anthropic:claude-haiku-4-5"]
      )

      assert Brando.AI.model_spec(Brando.Images.AltText.ai_opts()) == "anthropic:claude-haiku-4-5"
    end
  end

  test "field_ai_opts/2 lets app config fill in what the trait leaves out" do
    put_test_env(Brando.AI,
      prompts: [meta_description: [model: :default, prompt: "General field prompt"]]
    )

    opts = Brando.AI.field_ai_opts(TraitConfiguredMetaSchema, :meta_description)

    assert opts[:prompt] == "Trait configured meta prompt"
    assert opts[:model] == :default
  end

  # A model newer than the catalogue has unknown abilities, not none.
  test "model_info/1 reports image input as unknown for a model outside the catalogue" do
    put_test_env(Brando.AI, default_model: "anthropic:claude-imaginary-9")
    assert {:ok, %{image_input?: nil, input_price: nil}} = Brando.AI.model_info()

    put_test_env(Brando.AI, default_model: "anthropic:claude-opus-5-5")
    assert {:ok, %{image_input?: true}} = Brando.AI.model_info()
  end

  defp restore_env(app, key, value), do: Application.put_env(app, key, value)
end
