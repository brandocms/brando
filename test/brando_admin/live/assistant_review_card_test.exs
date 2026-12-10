defmodule BrandoAdmin.AssistantReviewCardTest do
  @moduledoc """
  The Apply click approves what the card shows, so a model's reply and a
  card hide nothing: the assistant's images do not load by themselves, and a
  change's whole text, its addresses and its markup are on the card.
  """
  # Grouped, one at a time: Proposals.apply takes the content proposal
  # advisory lock, which a test's sandbox transaction holds until the test ends
  use Brando.LiveCase, async: true, group: :shared_locks
  use Brando.Test

  require Ecto.Query

  alias Brando.AI.Agent
  alias Brando.AIStub
  alias Brando.Pages.Page

  @tail "A last sentence past any excerpt."
  @address "https://elsewhere.invalid/landing"
  @opening String.duplicate("Harmless opening words. ", 6)

  setup %{current_user: user} do
    AIStub.configure()
    fixtures = Brando.ProposalFixtures.context()
    Brando.Content.create_identifier(Page, fixtures.identity)
    Map.merge(fixtures, %{current_user: user})
  end

  defp first_uid(page) do
    (Repo.preload(Repo.get!(Page, page.id), entry_blocks: :block).entry_blocks |> hd()).block.uid
  end

  defp text_op(page, text) do
    %{
      "op" => "set_block_text",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => page.id},
      "block_uid" => first_uid(page),
      "ref" => "body",
      "text" => text
    }
  end

  defp propose(conn, user, ops) do
    {:ok, conversation} = Agent.start_conversation(user)

    AIStub.script([
      {:tools, [{"prepare_proposal", %{"summary" => "Tighten", "operations" => ops}}]},
      {:text, "Prepared."}
    ])

    {:ok, %{status: "completed"}} = Agent.send_message(conversation.id, "Tighten it", user, sync: true)
    {:ok, conversation} = Agent.get_conversation(conversation.id, user)
    {:ok, proposal} = Brando.Content.Proposals.get(conversation.proposal_id, user)
    {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
    {view, proposal}
  end

  defp apply!(proposal, user) do
    {:ok, _} = Brando.Content.Proposals.approve(proposal.id, proposal.version, user)
    {:ok, _} = Brando.Content.Proposals.apply(proposal.id, proposal.version, user)
  end

  defp change(view) do
    html = view |> render() |> Floki.parse_document!()

    {html |> Floki.find(".assistant-fields del") |> Floki.text(),
     html |> Floki.find(".assistant-fields ins") |> Floki.text()}
  end

  describe "a translation the proposal creates" do
    # The card in both admin languages: its own title, a draft, and no
    # publishing, since its texts are still to translate.
    test "has its own card, in English and Norwegian", %{conn: conn, current_user: user} do
      {:ok, source} =
        Brando.SyncTest.create_article(
          %{title: "Fjordhuset", slug: "fjordhuset-card", language: "no", status: "published"},
          user
        )

      op = %{
        "op" => "create_translation",
        "source" => %{"content_type" => "Brando.SyncTest.Article", "id" => source.id},
        "language" => "en",
        "ref" => "english"
      }

      {view, proposal} = propose(conn, user, [op])
      assert proposal.problems == []
      english = card_text(view)
      assert english =~ "Fjordhuset"
      assert has_element?(view, ~s([data-testid="assistant-action-create"]))
      refute has_element?(view, ".assistant-publish")

      user |> Ecto.Changeset.change(language: :no) |> Repo.update!()
      {:ok, view, _} = live(conn, "/admin/assistant/#{proposal.conversation_id}")
      norwegian = card_text(view)
      assert norwegian =~ "Fjordhuset"
      refute norwegian == english
    end
  end

  describe "a translate operation" do
    # Its apply saves the translation's whole pending version: the card says
    # so when that version brings more than the proposal's texts.
    test "says what else the apply saves", %{conn: conn, current_user: user} do
      alias Brando.Translations
      alias Brando.Translations.Work

      {:ok, source} =
        Brando.SyncTest.create_article(
          %{title: "Fjordhuset", slug: "fjordhuset-translate", language: "no", status: "published"},
          user
        )

      {:ok, target} = Translations.create_target(Brando.SyncTest.Article, source.id, :en, user)

      op = fn ->
        {:ok, %{units: units}} = Work.translation_units(Brando.SyncTest.Article, target.id)
        scope = %{type: "Elixir.Brando.SyncTest.Article", id: target.id, language: "en"}

        %{
          "op" => "translate",
          "target" => %{"content_type" => "Brando.SyncTest.Article", "id" => target.id},
          "source_digest" => Work.token(scope, Enum.filter(units, &(&1.key == "title"))),
          "texts" => %{"title" => "The fjord house"}
        }
      end

      {view, proposal} = propose(conn, user, [op.()])
      assert proposal.problems == []
      assert has_element?(view, ~s([data-testid="assistant-translate"]))
      refute has_element?(view, ~s([data-testid="assistant-translate-pending"]))

      {:ok, module} =
        Brando.Content.create_module(
          Brando.Factory.params_for(:module,
            name: %{"en" => "Text"},
            namespace: %{"en" => "Content"},
            help_text: %{},
            code: "{% ref refs.body %}",
            refs: [%{name: "body", uid: Brando.Utils.generate_uid(), data: %{type: "text", data: %{text: ""}}}]
          ),
          user
        )

      Brando.TranslationFixtures.add_block(source, module, user, "<p>Nytt avsnitt</p>", 0)
      {:ok, source} = Translations.load_entry(Brando.SyncTest.Article, source.id)
      Translations.source_saved(source)

      {view, proposal} = propose(conn, user, [op.()])
      assert proposal.problems == []
      assert has_element?(view, ~s([data-testid="assistant-translate-pending"]))
    end

    # Saving the pending version as it is: the card counts what it takes and
    # the texts it leaves to translate
    test "a sync_translation says what it takes and the texts it leaves", %{conn: conn, current_user: user} do
      alias Brando.Translations

      {:ok, source} =
        Brando.SyncTest.create_article(
          %{title: "Fjordhuset", slug: "fjordhuset-sync-card", language: "no", status: "published"},
          user
        )

      {:ok, target} = Translations.create_target(Brando.SyncTest.Article, source.id, :en, user)
      {:ok, _} = Brando.SyncTest.update_article(source.id, %{year: 2001}, user)
      {:ok, source} = Translations.load_entry(Brando.SyncTest.Article, source.id)
      Translations.source_saved(source)

      op = %{"op" => "sync_translation", "target" => %{"content_type" => "Brando.SyncTest.Article", "id" => target.id}}
      {view, proposal} = propose(conn, user, [op])
      assert proposal.problems == []

      card = view |> element(~s([data-testid="assistant-sync-translation"])) |> render()
      assert card =~ "English"
      text = view |> render() |> Floki.parse_document!() |> Floki.find(".assistant-placement") |> Floki.text()
      assert text =~ "1 source-controlled value"
      assert text =~ "Leaves 1 text to translate."
    end

    # A review unit: the source before and now, the translation before and now
    test "shows a review unit's source and translation before and now", %{conn: conn, current_user: user} do
      alias Brando.Translations
      alias Brando.Translations.Work

      {:ok, source} =
        Brando.SyncTest.create_article(
          %{title: "Fjordhuset", slug: "fjordhuset-review", language: "no", status: "published"},
          user
        )

      {:ok, target} = Translations.create_target(Brando.SyncTest.Article, source.id, :en, user)

      {:ok, _} =
        Translations.save_work(Brando.SyncTest.Article, target.id, %{texts: %{"title" => "The fjord house"}}, user)

      {:ok, _} = Brando.SyncTest.update_article(source.id, %{title: "Det nye fjordhuset"}, user)

      {:ok, %{units: units}} = Work.translation_units(Brando.SyncTest.Article, target.id)
      scope = %{type: "Elixir.Brando.SyncTest.Article", id: target.id, language: "en"}

      op = %{
        "op" => "translate",
        "target" => %{"content_type" => "Brando.SyncTest.Article", "id" => target.id},
        "source_digest" => Work.token(scope, Enum.filter(units, &(&1.key == "title"))),
        "texts" => %{"title" => "The new fjord house"}
      }

      {view, proposal} = propose(conn, user, [op])
      assert proposal.problems == []

      unit = ~s([data-testid="assistant-translate"] ~ dl [data-key="title"] dd)

      texts =
        view
        |> element(unit)
        |> render()
        |> Floki.parse_fragment!()
        |> hd()
        |> Floki.children()
        |> Enum.filter(&match?({_tag, _attributes, _children}, &1))
        |> Enum.map(&{elem(&1, 0), &1 |> Floki.text() |> String.trim()})

      assert texts == [
               {"span", "Fjordhuset"},
               {"span", "Det nye fjordhuset"},
               {"del", "The fjord house"},
               {"ins", "The new fjord house"}
             ]

      assert has_element?(view, unit <> " .assistant-translation-source del")
    end
  end

  defp card_text(view) do
    view
    |> element(~s([data-testid="assistant-create-translation"]))
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.text()
  end

  describe "the assistant's reply" do
    test "writes an image as a link, so nothing loads by itself", %{conn: conn, current_user: user} do
      {:ok, conversation} = Agent.start_conversation(user)

      reply = """
      Here: ![the chart](https://elsewhere.invalid/x.png?data=secret)
      ![](https://elsewhere.invalid/noalt.png)
      ![by reference][ref]

      [ref]: https://elsewhere.invalid/ref.png
      """

      AIStub.script([{:text, reply}])
      {:ok, %{status: "completed"}} = Agent.send_message(conversation.id, "Hello", user, sync: true)
      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")

      refute has_element?(view, ".assistant-text img")
      assert has_element?(view, ~s(.assistant-text a[href="https://elsewhere.invalid/x.png?data=secret"]), "the chart")
      assert has_element?(view, ~s(.assistant-text a[href="https://elsewhere.invalid/noalt.png"]), "noalt.png")
      assert has_element?(view, ~s(.assistant-text a[href="https://elsewhere.invalid/ref.png"]), "by reference")
    end
  end

  describe "a text change" do
    test "shows the whole text and its link address", %{conn: conn, current_user: user} = c do
      text = ~s(<p>#{@opening}#{@tail} <a href="#{@address}">read more</a></p>)
      {view, proposal} = propose(conn, user, [text_op(c.identity, text)])

      {_before, proposed} = change(view)
      assert proposed =~ @tail
      assert proposed =~ @address

      apply!(proposal, user)
    end

    test "a change only in an address shows both addresses", %{conn: conn, current_user: user} = c do
      {_view, first} =
        propose(conn, user, [text_op(c.identity, ~s(<p>Short <a href="https://good.invalid/">more</a></p>))])

      apply!(first, user)

      {view, _} = propose(conn, user, [text_op(c.identity, ~s(<p>Short <a href="#{@address}">more</a></p>))])
      {before, proposed} = change(view)

      assert before =~ "https://good.invalid/"
      assert proposed =~ @address
    end

    test "a change past the first words shows what differs", %{conn: conn, current_user: user} = c do
      {_view, first} = propose(conn, user, [text_op(c.identity, "<p>#{@opening}The old ending.</p>")])
      apply!(first, user)

      {view, _} = propose(conn, user, [text_op(c.identity, "<p>#{@opening}#{@tail}</p>")])
      {before, proposed} = change(view)

      assert before =~ "The old ending."
      assert proposed =~ @tail
      assert before != proposed
      # The unchanged words are left out, past some context
      assert String.starts_with?(proposed, "…")
      refute String.length(proposed) > String.length(@tail) + 42
    end

    test "a change only in formatting shows the markup", %{conn: conn, current_user: user} = c do
      {_view, first} = propose(conn, user, [text_op(c.identity, "<p>Plain words</p>")])
      apply!(first, user)

      {view, _} = propose(conn, user, [text_op(c.identity, "<p>Plain <strong>words</strong></p>")])
      {before, proposed} = change(view)

      assert before =~ "<p>Plain words</p>"
      assert proposed =~ "<strong>words</strong>"
    end

    test "shows remote media and styling, and not plain formatting", %{conn: conn, current_user: user} = c do
      text =
        ~s(<p><strong>Bold</strong> <span style="color: red">red</span></p>) <>
          ~s(<p><img src="https://elsewhere.invalid/x.png"></p>)

      {view, _} = propose(conn, user, [text_op(c.identity, text)])
      {_before, proposed} = change(view)

      assert proposed =~ ~s(<span style="color: red">red</span>)
      assert proposed =~ ~s(<img src="https://elsewhere.invalid/x.png">)
      refute proposed =~ "<strong>"
    end
  end

  describe "text one parser reads differently from another" do
    test "a Markdown autolink shows", %{conn: conn, current_user: user} = c do
      {view, _} = propose(conn, user, [text_op(c.identity, "<p>Read &lt;https://elsewhere.invalid/x&gt; today</p>")])
      {_before, proposed} = change(view)

      assert proposed =~ "https://elsewhere.invalid/x"
    end

    test "an address with a scheme the sanitizer drops shows", %{conn: conn, current_user: user} = c do
      {view, _} = propose(conn, user, [text_op(c.identity, ~s(<p><a href="steam://run/1">Free</a></p>))])
      {_before, proposed} = change(view)

      assert proposed =~ "steam://run/1"
    end

    test "a tag's shape inside an address stays in the address", %{conn: conn, current_user: user} = c do
      {view, _} =
        propose(conn, user, [text_op(c.identity, ~s(<p><a href="https://elsewhere.invalid/<b>x</b>">y</a></p>))])

      {_before, proposed} = change(view)

      assert proposed =~ "https://elsewhere.invalid/<b>x</b>"
    end

    test "text after an unclosed bracket shows", %{conn: conn, current_user: user} = c do
      {view, _} = propose(conn, user, [text_op(c.identity, "If a&lt;b see more of this")])
      {_before, proposed} = change(view)

      assert proposed =~ "see more of this"
    end

    test "an attribute after a slash still shows", %{conn: conn, current_user: user} = c do
      {view, _} = propose(conn, user, [text_op(c.identity, ~s(<p>Offer: <a/href="#{@address}">more</a></p>))])
      {_before, proposed} = change(view)

      assert proposed =~ @address
    end

    test "a stray end tag hides nothing after it", %{conn: conn, current_user: user} = c do
      text = ~s(<p>Short.</p></floki><p><a href="#{@address}">more</a></p>)
      {view, _} = propose(conn, user, [text_op(c.identity, text)])
      {_before, proposed} = change(view)

      assert proposed =~ @address
    end
  end

  test "a change only in line breaks shows them", %{conn: conn, current_user: user} = c do
    field = fn value ->
      %{
        "op" => "set_fields",
        "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
        "fields" => %{"meta_description" => value}
      }
    end

    {_view, first} = propose(conn, user, [field.("First sentence. Second sentence.")])
    apply!(first, user)

    {view, _} = propose(conn, user, [field.("First sentence.\n\nSecond sentence.")])
    {before, proposed} = change(view)

    assert before == "First sentence. Second sentence."
    assert proposed =~ "↵"
  end

  test "inline formatting adds no spaces to the words", %{conn: conn, current_user: user} = c do
    {view, _} = propose(conn, user, [text_op(c.identity, "<p>Pay 1<strong>0</strong>0 dollars.</p><p>Then more.</p>")])
    {_before, proposed} = change(view)

    assert proposed == "Pay 100 dollars. Then more."
  end

  test "a long text reopened after apply shows the text, not its tail", %{conn: conn, current_user: user} = c do
    {_view, proposal} = propose(conn, user, [text_op(c.identity, "<p>#{@opening}#{@tail}</p>")])
    apply!(proposal, user)

    {:ok, reopened, _} = live(conn, "/admin/assistant/#{proposal.conversation_id}")
    {_before, proposed} = change(reopened)

    assert proposed =~ "Harmless opening words."
    assert proposed =~ @tail
  end

  describe "a field change" do
    test "shows the whole value, and what differs in a long one", %{conn: conn, current_user: user} = c do
      field = fn value ->
        %{
          "op" => "set_fields",
          "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
          "fields" => %{"meta_description" => value}
        }
      end

      {_view, first} = propose(conn, user, [field.("#{@opening}The old ending.")])
      apply!(first, user)

      {view, _} = propose(conn, user, [field.("#{@opening}#{@tail}")])
      {before, proposed} = change(view)

      assert before =~ "The old ending."
      assert proposed =~ @tail
    end
  end

  test "a plain field shows its markup and entities as Apply stores them", %{conn: conn, current_user: user} = c do
    field = %{
      "op" => "set_fields",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
      "fields" => %{"meta_description" => "Fish &amp; chips at <b>Bob's</b>"}
    }

    {view, _} = propose(conn, user, [field])
    {_before, proposed} = change(view)

    assert proposed == "Fish &amp; chips at <b>Bob's</b>"
  end

  test "letters whose bytes look like whitespace to a byte regex stay whole", %{conn: conn, current_user: user} = c do
    {view, _} = propose(conn, user, [text_op(c.identity, "<p>Åpningstider à la carte</p>")])
    {_before, proposed} = change(view)

    assert proposed == "Åpningstider à la carte"
  end

  test "a plain field's angle bracket is what it says", %{conn: conn, current_user: user} = c do
    Brando.Repo.update_all(Ecto.Query.from(p in Page, where: p.id == ^c.identity.id), set: [title: "R<D og utvikling"])

    field = %{
      "op" => "set_fields",
      "target" => %{"content_type" => "Brando.Pages.Page", "id" => c.identity.id},
      "fields" => %{"title" => "Pris på utvikling"}
    }

    {view, _} = propose(conn, user, [field])
    {before, proposed} = change(view)

    assert before == "R<D og utvikling"
    assert proposed == "Pris på utvikling"
  end

  # The card shows its cover about 700 px wide: the 400 px square thumb is
  # blurry there and crops away the framing.
  describe "an entry card's cover" do
    defp cover_proposal(conn, user, c, image) do
      ops = [
        %Brando.Content.Proposals.InsertBlock{
          target: {Page, c.identity.id},
          module: c.case_module.id,
          media: %{cover: {:image, image.id}}
        }
      ]

      {:ok, conversation} = Agent.start_conversation(user)
      {:ok, proposal} = Brando.Content.Proposals.propose(ops, user, conversation_id: conversation.id)
      conversation |> Ecto.Changeset.change(proposal_id: proposal.id) |> Brando.Repo.update!()
      {:ok, view, _} = live(conn, "/admin/assistant/#{conversation.id}")
      view
    end

    test "takes the image's larger sizes, cropped around its focal point", %{conn: conn, current_user: user} = c do
      image =
        Brando.Factory.insert(:image,
          creator_id: user.id,
          width: 2000,
          height: 1500,
          focal: %Brando.Images.Focal{x: 30, y: 70}
        )

      html = conn |> cover_proposal(user, c, image) |> render() |> Floki.parse_document!()
      [cover] = Floki.find(html, ".assistant-card-cover img")
      [src] = Floki.attribute(cover, "src")
      [srcset] = Floki.attribute(cover, "srcset")

      refute src =~ "/thumb/"
      assert src =~ "/medium/"
      assert srcset =~ ~r{/medium/1\.jpg \d+w}
      assert srcset =~ ~r{/xlarge/1\.jpg \d+w}
      refute srcset =~ "/thumb/"
      assert Floki.attribute(cover, "sizes") != []
      assert Floki.attribute(cover, "style") == ["object-position: 30% 70%;"]

      # The change list's inline thumbs stay small.
      assert html |> Floki.find(".assistant-inline-media img") |> Floki.attribute("src") |> Enum.all?(&(&1 =~ "/thumb/"))
    end

    test "is the original while the image has no sizes", %{conn: conn, current_user: user} = c do
      image = Brando.Factory.insert(:image, creator_id: user.id, sizes: %{})

      html = conn |> cover_proposal(user, c, image) |> render() |> Floki.parse_document!()
      [cover] = Floki.find(html, ".assistant-card-cover img")

      assert Floki.attribute(cover, "src") == ["/media/image/1.jpg"]
      assert Floki.attribute(cover, "srcset") == []
      assert Floki.attribute(cover, "style") == ["object-position: 50% 50%;"]
    end
  end
end
