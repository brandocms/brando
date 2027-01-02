defmodule BrandoAdmin.WorkingCopyDocumentsTest do
  # An older revision opened as a working copy, and the entry it is of, are two
  # documents. Ann has the entry open in one or two browser tabs, opens revisions,
  # leaves them, loses her connection, types online and offline, takes over from her
  # other tab, activates and saves. Bob types, adds, moves, deletes and saves beside
  # her in the entry, or opens the address of her copy, which gives him one of his own. A
  # proposal takes a block out of the entry, and is undone. In any order, and whatever session
  # ends, after each step:
  #
  #   * the fields and the blocks of a page are those of one document, and that is the
  #     one the page says it shows;
  #   * nothing typed in a copy is in the entry or in somebody else's copy, and nothing
  #     typed in the entry in a copy;
  #   * a save has stored what the page showed;
  #   * what somebody has translated and saved stays, also where the source has changed
  #     since. It is on the work list again then, until somebody translates it once more;
  #   * every typed text is shown, or stored, or in a draft of whoever typed it. When
  #     all have left, it is offered to them in words.
  #
  # Told from what an editor sees and what is stored. The model beside it (`world/1`)
  # says what each document holds. A page belongs to the document it shows all of, and
  # a step says which it can be. What the model lets through:
  #
  #   * what was unsaved in the entry when a revision was opened there goes when that
  #     copy is saved or activated: its editor has been asked. When the entry's session
  #     has begun again since, it can stay. A copy opened by its address replaces nothing;
  #   * what was typed in a copy goes when a revision is activated from it;
  #   * typing over a text one sees lets go of it, and typing in a place in the entry of
  #     what one had typed there and a colleague's was kept instead of;
  #   * typed offline, a text is there again when the page is back in its document. In the
  #     entry a colleague's stays that was typed there meanwhile, and the page says so. In
  #     a copy nobody is ever asked. When the block is taken out since, or the page only
  #     shows, a draft will do;
  #   * a page that is back can bring what is in a draft of its editor's from the entry;
  #   * a copy can be without a block of its own when a colleague took it out while nobody
  #     edited the copy: a tab only showed it, or the process of a page that was left had
  #     it. Nobody can bring the block back then, and its editor is told. One that the
  #     revision only has in another place can be there again when the copy is opened anew;
  #   * after a write, an order somebody had not saved can be any. So can a copy's, once
  #     a colleague has saved another;
  #
  # The steps are drawn by a fixed seed. `SWEEP=1..50 mix test --include every_combination`
  # with this file draws more sequences, and `SWEEP=17..17` one of them; once a week others
  # are drawn (`.github/workflows/every-combination.yml`). `SHRINK=1` leaves out steps as
  # long as it fails. A failure prints its steps, which `KIND=article` and
  # `SEQUENCE='[{:ann, :revision, 1}, …]'` play, with `SITE=1` as an even run has them, and
  # with `IN_TURN=1` as every third.
  #
  # Grouped, one at a time: ProposalFixtures' module saves broadcast to every open form.
  use Brando.LiveCase, async: true, group: :shared_locks

  import Brando.EditSessionEditors, only: [text_path: 0]
  import Ecto.Query, only: [from: 2]

  alias Brando.Content.Block
  alias Brando.Drafts.RecoveryDraft
  alias Brando.EditSession
  alias Brando.ProposalFixtures
  alias Brando.Revisions
  alias Brando.RichTextDefaultFormTest.Note
  alias Brando.SyncTest
  alias Brando.SyncTest.Article
  alias Brando.SyncTest.ArticleQuote, as: Quote
  alias Brando.Test.EditorSequences, as: Sequences
  alias Brando.Test.EditorTab
  alias Brando.Test.EditSessionFlushes
  alias Brando.Test.FormRows
  alias Brando.Translations
  alias Brando.Translations.Sync
  alias Brando.Translations.WorkItem
  alias BrandoAdmin.Components.Form
  alias BrandoAdmin.Components.Form.BlockField
  alias BrandoAdmin.Components.Form.BlockField.Ops
  alias Ecto.Changeset

  # A site's session waits for its editors, and writes once a second. Every other run has
  # those, where the tests have neither.
  @site [grace_period: 30_000, flush_interval: 1_000]

  # In every third run a page opens with one block (`BlockField`, "Drawn in turn"). The
  # others are drawn when it is looked at, and have waited until then.

  # How many of each kind a run plays when it isn't asked for more
  @played %{article: 3, boxes: 3, long: 1, note: 3, translation: 3}
  @runs Sequences.runs(1..3)
  @steps 25
  @claim ~s([data-testid="tab-notice"] button[phx-click="brando_tab_claim"])
  @offers "button[phx-click=draft_open]"
  @panel ~s([data-testid="draft-panel"])
  @typed_over ~s([data-testid="typed-over"])
  # A translation has more places: a table, the titles of two pictures, an HTML block's
  # parameter and a note on a related entry in its first block, and two rows of its own. In a
  # document they are as its fields.
  @cells ~w(cell1 cell2)
  @shots ~w(shot1 shot2)
  @named ~w(ingress_77 note)
  @quotes ~w(quote1 quote2)
  @source [:adds, :changes, :takes, :cuts, :renames, :quotes, :shots, :named]

  # The page's own script runs in it (`EditorTab`)
  if !System.find_executable("node") and System.get_env("CI") == nil do
    IO.puts(:stderr, "Skipping #{inspect(__MODULE__)}: it needs Node, which isn't on the path")
    @moduletag skip: "needs Node on the path"
  end

  setup %{current_user: ann, conn: conn} = c do
    if c[:site?], do: put_test_env(EditSession, @site)
    if c[:in_turn?], do: put_test_env(:blocks_in_turn, {1, 1})
    bob = Factory.insert(:random_user, role: :superuser, config: %Brando.Users.UserConfig{})
    for user <- [ann, bob], do: @endpoint.subscribe("user:#{user.id}")
    conns = %{ann: conn, ann2: conn, bob: log_in_user(build_conn(), bob)}
    {:ok, ann: ann, bob: bob, conns: conns, fixtures: ProposalFixtures.context()}
  end

  for run <- @runs, {kind, played} <- @played do
    @tag kind: kind, site?: rem(run, 2) == 0, in_turn?: rem(run, 3) == 0
    @tag timeout: 200_000, every_combination: run > played
    test "#{kind} #{run}: a page shows one document, and nothing typed is lost", c do
      :rand.seed(:exsss, {:erlang.phash2(c.kind), unquote(run), 1})
      sound(c, @steps)
    end
  end

  @found [
    {:article, "a copy that comes back shows nothing that others haven't saved",
     [
       {:bob, :type, 3, :heard},
       {:bob, :insert, 1},
       {:bob, :delete, 3},
       {:ann, :revision, 1},
       {:ann, :type, "title", :heard},
       {:ann, :offline, :noticed},
       {:ann, :online},
       {:ann, :save}
     ]},
    {:article, "a copy that is opened again has the blocks of its revision, also one a colleague took out",
     [
       {:ann, :revision, 1},
       {:ann, :type, 2, :heard},
       {:ann, :back},
       {:bob, :delete, 1},
       {:bob, :save},
       {:ann, :restore}
     ]},
    {:article, "what was typed in a block that a copy can't get back is in the draft",
     [
       {:ann, :revision, 2},
       {:ann, :type, 2, :heard},
       {:ann, :reload, :unnoticed},
       {:ann, :offline, :noticed},
       {:bob, :delete, 1},
       {:bob, :save},
       {:ann, :online}
     ]},
    {:translation, "a copy whose old process is there has nothing new from the source",
     [{:ann, :revision, 1}, {:ann, :offline, :unnoticed}, {:ann, :online}]},
    {:translation, "a copy that comes back has nothing new from the source",
     [{:ann, :revision, 1}, {:bob, :close}, {:ann, :offline, :noticed}, {:ann, :online}]},
    {:article, "a copy is over in every tab when a revision is activated from it",
     [{:ann, :revision, 1}, {:ann2, :beside}, {:ann2, :claim}, {:ann2, :activate, 2}, {:ann2, :type, 1, :heard}]},
    {:article, "what somebody has typed and taken back is the revision's that is activated",
     [{:ann, :type_back, 1}, {:ann, :type_back, "title"}, {:bob, :activate, 2}]},
    {:article, "it is a copy's that is saved",
     [{:ann, :revision, 2}, {:bob, :type_back, 1}, {:bob, :type_back, "title"}, {:ann, :save}]},
    {:boxes, "a container that comes back for one of its blocks has the others of the stored one",
     [{:ann, :save}, {:ann, :revision, 3}, {:ann, :type, 5, :heard}, {:bob, :open}, {:bob, :activate, 1}] ++
       [{:bob, :save}, {:ann, :save}]},
    {:boxes, "it has them at once when the same save takes the one out and brings the other",
     [{:ann, :close}, {:ann2, :open}, {:ann2, :save}, {:ann2, :revision, 2}, {:bob, :follow}, {:ann2, :save}] ++
       [{:ann2, :revision, 3}, {:server, :answers}, {:bob, :type, 4, :heard}, {:ann2, :save}]},
    {:boxes, "what such a container has from the stored one is shown as it was saved last",
     [{:bob, :save, {:ann, :save, 1}}, {:ann, :activate, 1}, {:ann, :revision, 4}, {:source, :grows}] ++
       [{:bob, :type_on, {7, :grows}, :save}, {:bob, :save}]},
    {:article, "a copy a revision was activated from doesn't open again",
     [{:ann, :revision, 1}, {:ann, :activate, 2}, {:ann, :restore}, {:ann, :type, 1, :heard}]},
    {:article, "a block two copies have brought back is each copy's own, also when one is saved",
     [
       {:ann, :revision, 1},
       {:ann2, :open},
       {:ann2, :revision, 2},
       {:bob, :delete, 1},
       {:bob, :save},
       {:ann, :save},
       {:ann2, :save}
     ]},
    {:note, "a copy is over in every tab when it is saved, without blocks too",
     [{:ann, :revision, 1}, {:ann2, :beside}, {:ann2, :claim}, {:ann2, :save}, {:ann2, :type, "title", :heard}]},
    {:note, "a copy without blocks is over in every tab when a revision is activated from it",
     [
       {:ann, :revision, 1},
       {:ann2, :beside},
       {:ann2, :claim},
       {:ann2, :activate, 2},
       {:ann, :claim},
       {:ann, :type, "title", :heard}
     ]},
    {:article, "typing in a field of a copy isn't taken for that in the same field of the entry",
     [
       {:ann, :type, "title", :unheard},
       {:ann, :revision, 1},
       {:ann, :offline, :noticed},
       {:ann, :type, "title", :heard},
       {:ann, :online}
     ]},
    # 313 of the drawn ones, and the same in a field once nobody knows whose the text was
    {:article, "what an editor types on isn't kept from a block they had typed in themselves",
     [
       {:ann, :type, 2, :unheard},
       {:ann, :offline, :noticed},
       {:bob, :save},
       {:ann, :type, 2, :heard},
       {:ann, :online}
     ]},
    {:article, "what an editor types on isn't kept from a field they had typed in themselves",
     [
       {:ann, :type, "title", :unheard},
       {:ann, :offline, :noticed},
       {:bob, :save},
       {:bob, :close},
       {:ann, :type, "title", :heard},
       {:ann, :online}
     ]},
    {:article, "what a colleague types in a block that a copy hasn't is there when that is saved",
     [
       {:bob, :insert, 3},
       {:bob, :save},
       {:bob, :close},
       {:ann, :close},
       {:bob, :open},
       {:ann, :open},
       {:ann, :revision, 1},
       {:bob, :type, 3, :heard},
       {:ann, :save}
     ]},
    {:note, "a field a copy has nothing of its own in follows what a colleague saves",
     [{:ann, :revision, 1}, {:bob, :type, "subtitle", :heard}, {:bob, :save}, {:ann, :save}]},
    {:translation, "a copy can be saved after a colleague has saved what came from the source",
     [{:ann, :revision, 1}, {:bob, :save}, {:ann, :save}]},
    {:note, "what a copy saved stays when a colleague has saved that field before it",
     [{:ann, :revision, 1}, {:bob, :type, "title", :heard}, {:bob, :save}, {:ann, :save}, {:bob, :save}]},
    {:note, "what a copy's page activated stays when a colleague has saved that field before it",
     [{:ann, :revision, 1}, {:bob, :type, "title", :heard}, {:bob, :save}, {:ann, :activate, 2}, {:bob, :save}]},
    {:translation, "what a colleague types while a copy is open is there when that is saved",
     [{:ann, :revision, 1}, {:bob, :type, 2, :heard}, {:ann, :save}]},
    {:translation, "an activated revision shows its own text when the source has something new",
     [{:ann, :activate, 1}, {:ann, :save}, {:ann, :activate, 2}]},
    {:article, "a copy in a tab that doesn't edit stays what it is when its session begins again",
     [{:ann, :revision, 1}, {:ann2, :beside}, {:ann2, :claim}, {:ann2, :back}, {:crash, :ann}]},
    {:article, "a copy in a tab that doesn't edit follows what a colleague saves",
     [{:ann, :revision, 1}, {:ann2, :beside}, {:ann2, :claim}, {:ann2, :back}, {:bob, :type, 3, :heard}, {:bob, :save}]},
    {:article, "a copy without blocks of its own follows what was saved while nobody had it open",
     [
       {:ann, :activate, 2},
       {:ann, :revision, 2},
       {:ann, :type, "subtitle", :heard},
       {:ann, :offline, :noticed},
       {:bob, :delete, 1},
       {:bob, :save},
       {:ann, :online}
     ]},
    {:note, "what a colleague has typed and saved isn't taken for work in a copy",
     [
       {:ann, :revision, 1},
       {:bob, :close},
       {:ann, :type, "subtitle", :heard},
       {:bob, :open},
       {:ann, :offline, :unnoticed},
       {:ann, :online},
       {:ann, :back},
       {:bob, :type, "subtitle", :heard},
       {:bob, :save}
     ]},
    {:article, "what a colleague types meanwhile stays, and what was typed offline is offered",
     [
       {:ann, :offline, :noticed},
       {:bob, :type, 2, :heard},
       {:ann, :type, 2, :heard},
       {:ann, :type, "title", :heard},
       {:ann, :online},
       {:ann, :use},
       {:ann, :save}
     ]},
    {:article, "what is typed offline in a copy is in it, whatever a colleague has saved there",
     [
       {:ann, :revision, 1},
       {:ann, :offline, :noticed},
       {:bob, :type, 3, :heard},
       {:bob, :type, "subtitle", :heard},
       {:bob, :save},
       {:ann, :type, 3, :heard},
       {:ann, :type, "subtitle", :heard},
       {:ann, :online}
     ]},
    {:article, "a page that is back at the address of a copy that is over is the entry's",
     [
       {:ann, :revision, 1},
       {:ann2, :beside},
       {:ann, :offline, :noticed},
       {:ann2, :claim},
       {:ann2, :save},
       {:ann, :online}
     ]},
    {:article, "what is typed over a colleague's text that is shown in its place is in the entry",
     [
       {:ann, :offline, :noticed},
       {:bob, :type, 1, :heard},
       {:bob, :type, "subtitle", :heard},
       {:ann, :type, 1, :heard},
       {:ann, :type, "subtitle", :heard},
       {:ann, :online},
       {:ann, :offline, :noticed},
       {:ann, :type, 1, :heard},
       {:ann, :type, "subtitle", :heard},
       {:ann, :online}
     ]},
    {:note, "what is typed over again offline is gone, though its copy is saved meanwhile",
     [
       {:ann, :revision, 1},
       {:ann, :offline, :noticed},
       {:ann, :type, "subtitle", :heard},
       {:ann2, :beside},
       {:ann2, :save},
       {:ann, :type, "subtitle", :heard}
     ]},
    {:article, "what an editor types on isn't kept from what they saved after their session died",
     [
       {:ann, :type, 3, :unheard},
       {:ann, :type, "title", :unheard},
       {:crash, :entry},
       {:ann, :save},
       {:ann, :offline, :noticed},
       {:ann, :type, 3, :heard},
       {:ann, :type, "title", :heard},
       {:ann, :online}
     ]},
    {:article, "what a colleague left in a block stays theirs when only a tab that shows it begins its session again",
     [
       {:ann2, :open},
       {:ann2, :claim},
       {:bob, :type, 2, :heard},
       {:bob, :close},
       {:ann2, :close},
       {:crash, :entry},
       {:bob, :open},
       {:bob, :move, 2, 1}
     ]},
    {:article, "a block that two editors of one address have each changed is there from both when it was taken out",
     [
       {:bob, :delete, 1},
       {:bob, :save},
       {:ann, :activate, 1},
       {:ann, :revision, 2},
       {:bob, :follow},
       {:ann, :type, 2, :heard},
       {:bob, :type, 2, :heard},
       {:ann2, :open},
       {:ann2, :activate, 3},
       {:ann, :save},
       {:bob, :save}
     ]},
    {:note, "a page holds nothing any more that it typed before its copy was saved",
     [{:ann, :revision, 1}, {:ann, :type, "title", :unheard}, {:ann, :save}]}
  ]

  # What the source has got goes in the blocks beneath what somebody has typed
  @translated [
    {"what a colleague types in the source's new block is there when a copy from before it is saved",
     [{:ann, :revision, 1}, {:bob, :type, 3, :heard}, {:ann, :save}, {:bob, :save}]},
    {"what an editor types in the source's new block is there when that is stored from elsewhere",
     [{:bob, :type, 3, :heard}, {:server, :answers}, {:bob, :save}]},
    {"what a colleague types over a text that the source has changed is there when a copy is saved",
     [{:source, :changes}, {:bob, :type, 2, :heard}, {:ann, :revision, 1}, {:ann, :save}, {:bob, :save}]},
    {"what an editor types in a text that the source changes meanwhile is there after a colleague's save",
     [{:bob, :type, 2, :heard}, {:source, :changes}, {:ann, :activate, 1}, {:bob, :save}]},
    {"an activated revision has its own text where the source had something new",
     [{:source, :changes}, {:ann, :save}, {:bob, :save}, {:ann, :activate, 3}, {:bob, :save}]},
    {"a revision from before a stored block of the source's is activated, and the translation can be saved",
     [{:ann, :save}, {:source, :adds}, {:bob, :save}, {:ann, :activate, 1}, {:bob, :save}, {:ann, :save}]},
    {"a revision from before a block that a colleague types in is activated, and the translation can be saved",
     [{:ann, :save}, {:bob, :type, 3, :heard}, {:ann, :activate, 1}, {:bob, :save}, {:ann, :save}]},
    {"a block the source takes back goes, and what was typed in it is in the draft",
     [{:bob, :type, 3, :heard}, {:source, :takes}, {:ann, :activate, 1}, {:bob, :save}]},
    {"a block that was stored, and is in the revision that is activated, is there once",
     [{:ann, :save}, {:ann, :activate, 1}, {:ann, :save}, {:ann, :activate, 3}, {:ann, :save}]},
    {"a copy brings back a block of the source's",
     [{:ann, :save}, {:ann, :activate, 1}, {:ann, :save}, {:ann, :revision, 3}, {:ann, :save}]},
    {"what an editor types in a field that the source changes stays, and the other fields are the source's",
     [{:bob, :type, "title", :heard}, {:source, :renames}, {:ann, :save}, {:source, :renames}, {:bob, :save}]},
    {"a source that changes while the translation is open is in every page at once",
     [
       {:bob, :type, "title", :heard},
       {:source, :renames},
       {:source, :adds},
       {:ann, :type, "subtitle", :heard},
       {:source, :changes}
     ]},
    {"an activated revision has the source's year at once",
     [{:source, :renames}, {:bob, :type, "title", :heard}, {:ann, :activate, 1}, {:bob, :save}]},
    {"a translated block that a copy brings back is a translation still",
     [
       {:bob, :type, 3, :heard},
       {:bob, :save},
       {:ann, :activate, 1},
       {:ann, :revision, 3},
       {:ann, :save},
       {:bob, :save}
     ]},
    {"a translated block that a copy brings back is a translation still, in the place of the source's own",
     [
       {:bob, :type, 3, :heard},
       {:bob, :save},
       {:ann, :activate, 1},
       {:ann, :save},
       {:ann, :revision, 3},
       {:ann, :save},
       {:bob, :save}
     ]},
    {"a block of the source's that a copy has its own of is there once when the entry gets it again",
     [{:server, :answers}, {:ann, :activate, 2}, {:ann, :revision, 3}, {:ann, :type, 3, :heard}, {:bob, :save}] ++
       [{:ann, :save}, {:source, :renames}, {:bob, :save}]},
    {"a block that is translated in a copy is the source's still when a colleague's save took it out",
     [{:ann, :revision, 1}, {:bob, :save}, {:ann, :type, 3, :heard}, {:bob, :follow}, {:bob, :save}] ++
       [{:ann, :save}, {:bob, :save}]},
    {"a copy from before a stored block of the source's can be saved",
     [{:ann, :save}, {:ann, :revision, 1}, {:ann, :save}, {:bob, :save}]},
    {"what somebody types in a block during the save that takes it out is in their draft",
     [{:source, :takes, :unheard}, {:ann, :save, {:bob, 3}}]},
    {"what somebody types in a row during the save that takes it out is in their draft",
     [{:source, :cuts, :unheard}, {:ann, :save, {:bob, "cell2"}}]},
    {"what somebody has typed in a row that the source takes out is in their draft",
     [{:bob, :type, "cell2", :heard}, {:source, :cuts}, {:server, :answers}]},
    {"what was typed in a block the source takes out before the session began again is in the draft",
     [{:source, :takes, :unheard}, {:bob, :type, 3, :unheard}, {:crash, :entry}]},
    {"what somebody types in a block during a save is in the draft when the source has taken it out since",
     [{:bob, :save}, {:ann, :save, {:bob, 3}}, {:source, :takes}, {:crash, :entry}]},
    {"what was typed offline in a row goes in with one click where the source's is over a saved one",
     [{:ann, :type_back, "quote2"}, {:ann, :save}, {:ann, :offline, :unnoticed}, {:source, :quotes}] ++
       [{:ann, :type, "quote2", :heard}, {:ann, :online}, {:ann, :use}, {:ann, :activate, 2}, {:crash, :entry}]},
    {"what was typed offline in a row where a colleague's is stays on offer when the source changes that",
     [{:ann, :offline, :noticed}, {:bob, :type, "quote1", :heard}, {:ann, :type, "quote1", :heard}] ++
       [{:source, :quotes}, {:ann, :online}]},
    {"what an editor types about a picked entry stays when they type on after something else wrote the block",
     [{:server, :answers}, {:bob, :type, "note", :heard}, {:bob, :type, 1, :heard}, {:bob, :save}]},
    {"what was typed in a row the source takes out before the session began again is in the draft",
     [{:source, :cuts, :unheard}, {:bob, :type, "cell2", :unheard}, {:crash, :entry}]},
    {"what was typed in a row that the source took out is in the draft when its editor types on in a new session",
     [{:bob, :type, "cell2", :heard}, {:source, :cuts}, {:ann, :save}, {:crash, :entry}, {:bob, :type, 1, :heard}]},
    {"what was typed in a row that is gone is on offer once the rest of its draft was restored, in a new session too",
     [{:ann, :type, "cell2", :heard}, {:source, :cuts}, {:ann, :revision, 4}, {:bob, :follow}, {:ann, :save}] ++
       [{:ann, :type, 1, :heard}, {:ann, :restore}, {:crash, :entry}]},
    {"what a colleague has translated and saved stays when that is announced during a save",
     [{:source, :quotes}, {:ann, :save, {:bob, :save, "quote1"}}]},
    {"a field that somebody has saved as it was is the source's when another is typed in",
     [{:bob, :type_back, "title"}, {:bob, :save}, {:source, :renames}, {:ann, :type, "subtitle", :heard}, {:ann, :save}]},
    {"what everybody has typed is there after a save during which the source changes",
     [{:bob, :type, 2, :heard}, {:ann, :type, "shot1", :heard}, {:ann, :type, "quote2", :heard}] ++
       [{:ann, :save, {:source, :renames}}, {:bob, :save}]},
    {"a text from before the source changed it is on the work list still when somebody who came later saves it",
     [{:ann, :close}, {:bob, :type, 2, :heard}, {:bob, :type, "quote1", :heard}, {:bob, :type, "shot2", :heard}] ++
       [{:source, :changes}, {:source, :quotes}, {:source, :shots}, {:ann, :open}, {:ann, :save}]},
    {"what a colleague types over a saved text is in the save of who hasn't heard of it",
     [{:bob, :type, "title", :heard}, {:bob, :type, "quote1", :heard}, {:bob, :save}] ++
       [{:ann, :save, {:behind, :bob, "title"}}, {:ann, :save, {:behind, :bob, "quote1"}}]},
    {"a text that is typed in an input that has the source's earlier one is on the work list still",
     [{:ann, :type_on, {"title", :renames}, :save}, {:ann, :type_on, {2, :changes}, :save}] ++
       [{:ann, :type_on, {"quote1", :quotes}, :save}, {:ann, :type_on, {"shot1", :shots}, :save}] ++
       [{:ann, :type_on, {"ingress_77", :named}, :save}, {:bob, :save}]},
    {"it is also when the session begins again meanwhile",
     [{:ann, :type_on, {"title", :renames}, :crash}, {:ann, :type_on, {2, :changes}, :crash}, {:bob, :save}]},
    {"a title that a saved copy takes back is the source's, where nobody has translated it",
     [{:ann, :save}, {:source, :renames}, {:ann, :type, "title", :heard}, {:ann, :revision, 3}, {:ann, :save}]},
    {"what somebody has typed and taken back is the source's when that changes it",
     [{:ann, :type_back, 1}, {:ann, :type_back, "title"}, {:ann, :type_back, "quote1"}] ++
       [{:source, :changes}, {:source, :renames}, {:source, :quotes}]},
    {"a text in a block that a colleague's copy has taken out is its translation when it is back and saved",
     [{:ann, :revision, 3}, {:bob, :save}, {:ann, :type, 3, :heard}, {:bob, :follow}, {:bob, :save}, {:ann, :save}]},
    {"it is also when the page was loaded again and the session has begun again meanwhile",
     [{:ann, :revision, 3}, {:bob, :save}, {:ann, :type, 3, :heard}, {:bob, :follow}, {:bob, :save}] ++
       [{:ann, :reload, :noticed}, {:crash, :ann}, {:ann, :save}]},
    {"it is also when something is typed in it once the page was loaded again",
     [{:ann, :revision, 3}, {:bob, :save}, {:ann, :type, 3, :heard}, {:bob, :follow}, {:bob, :save}] ++
       [{:ann, :reload, :noticed}, {:ann, :type, 3, :heard}, {:ann, :save}]}
  ]

  for {name, steps} <- @translated do
    @tag kind: :translation, timeout: 200_000
    test("translation: #{name}", c, do: sound(c, unquote(Macro.escape(steps))))
  end

  for {kind, name, steps} <- @found do
    @tag kind: kind, timeout: 200_000
    test("#{kind}: #{name}", c, do: sound(c, unquote(Macro.escape(steps))))
  end

  if sequence = System.get_env("SEQUENCE") do
    @tag kind: String.to_atom(System.get_env("KIND", "article")), timeout: 200_000
    @tag site?: System.get_env("SITE") == "1", in_turn?: System.get_env("IN_TURN") == "1"
    @sequence sequence |> Code.eval_string() |> elem(0)
    test("the sequence asked for", c, do: sound(c, @sequence))
  end

  ## Sequences

  defp sound(c, steps),
    do: Sequences.sound(steps, &play(c, &1), ["crashed", "says", "saved", "sees", "nowhere", "not on offer"])

  # Plays the steps, or so many that are drawn, and gives the first problem
  defp play(c, steps) do
    for {key, value} <- [steps: [], told: [], names: [], blocks: %{}, in_box: [], texts: MapSet.new(), tabs: []],
        do: Process.put(key, value)

    w = c |> entry(c.kind) |> world()
    w = if is_list(steps), do: Enum.reduce(steps, w, &(take(&2, &1) || &2)), else: draw(w, steps)
    offered(w)
    nil
  catch
    {:problem, problem} -> problem
    :exit, reason -> "a page crashed: " <> String.slice(Exception.format_exit(reason), 0, 1500)
    :error, %RuntimeError{message: message} -> "a page crashed: " <> String.slice(message, 0, 400)
  after
    for view <- Process.get(:tabs), Process.alive?(view.pid), do: kill_live(view)
    EditSessionFlushes.stop(self())
    Sequences.drop_messages()
  end

  defp draw(w, 0), do: w

  defp draw(w, left) do
    step = next(w)

    case take(w, step) do
      nil -> draw(w, left)
      w -> w |> and_then(step) |> draw(left - 1)
    end
  end

  # What a form stands on is another then. Somebody types in any place, and somebody saves.
  defp and_then(w, step) do
    who = fn -> Enum.random([:ann, :ann2, :bob]) end
    steps = if moves?(step), do: [{who.(), :type, part(w), :heard}, {who.(), :save}], else: []
    steps = if match?({:site, :without, _n}, step), do: [{:site, :undoes} | steps], else: steps
    for step <- steps, :rand.uniform(2) == 1, reduce: w, do: (w -> take(w, step) || w)
  end

  defp moves?({:source, _what}), do: true
  defp moves?({:server, what}), do: what == :answers
  defp moves?(step), do: elem(step, 1) in [:save, :activate]

  # What somebody does next, by where they are
  defp next(w) do
    who = if w.tabs.ann2 && :rand.uniform(2) == 1, do: :ann2, else: :ann
    Sequences.pick(next(w, who, w.tabs[who], :rand.uniform(4)) ++ others(w, :rand.uniform(4)))
  end

  defp next(_w, who, nil, _n), do: [{9, {who, :open}}, {3, {who, :beside}}]
  defp next(w, who, %{online?: false}, _n), do: [{7, {who, :online}}, {5, {who, :type, part(w), :heard}}]

  defp next(w, who, _tab, n) do
    server = Enum.random([:noticed, :unnoticed])

    [
      {6, {who, :type, part(w), Enum.random([:heard, :heard, :unheard])}},
      {3, {who, :offline, server}},
      {1, {who, :reload, server}},
      {1, {who, :save}},
      {1, {who, :save, {:bob, :save, part(w)}}},
      {1, {who, :type_back, part(w)}},
      {2, {who, :save, {:behind, :bob, part(w)}}},
      {1, {who, :activate, n}},
      {5, {who, :claim}},
      {3, {who, :restore}},
      {3, {who, :use}},
      {1, {who, :keep}},
      {1, {who, :close}}
    ] ++
      if w.shows[who] == :entry,
        do: [{5, {who, :revision, n}}, {1, {:crash, :entry}}],
        else: [
          {1, {who, :revision, n}},
          {2, {who, :save}},
          {1, {who, :back}},
          {1, {who, :saved_version}},
          {1, {:crash, who}}
        ]
  end

  defp others(%{tabs: %{bob: nil}}, _n),
    do: [{3, {:bob, :open}}, {1, {:bob, :follow}}, {1, {:server, :notices}}, {1, {:server, :waits}}]

  defp others(w, n) do
    changes = if w.c[:box], do: [:adds, :changes, :takes, :takes, :grows], else: @source

    source =
      if w.c.kind == :translation,
        do: [
          {1, {:server, :answers}},
          {1, {Enum.random([:ann, :ann2, :bob]), :save, {:source, Enum.random(changes)}}},
          {2,
           {Enum.random([:ann, :ann2, :bob]), :type_on, {part(w), Enum.random(changes)}, Enum.random([:save, :crash])}},
          {1, {:source, Enum.random(changes), :unheard}} | for(what <- changes, do: {1, {:source, what}})
        ],
        else: []

    source ++
      [
        {3, {:bob, :type, part(w), :heard}},
        {1, {:bob, :save}},
        {1, {:bob, :save, {Enum.random([:ann, :ann2]), :save, part(w)}}},
        {1, {Enum.random([:ann, :ann2]), :save, {:bob, part(w)}}},
        {1, {:bob, :close}},
        {2, {:ann2, :open}},
        {2, {:ann2, :beside}},
        {1, {:server, :notices}},
        {1, {:server, :waits}},
        {2, {:site, :without, n}},
        {1, {:site, :undoes}}
      ] ++
      if w.shows.bob == :entry,
        do: [
          {1, {:bob, :insert, n}},
          {1, {:bob, :move, n, Enum.random([1, -1])}},
          {1, {:bob, :delete, n}},
          {2, {:bob, :follow}}
        ],
        else: [{1, {:bob, :activate, n}}, {1, {:bob, :back}}, {1, {:crash, :bob}}]
  end

  # A field, or a block by its place on the page
  defp part(%{c: %{kind: :note}}), do: Enum.random(["title", "subtitle"])

  defp part(%{c: %{box: true}}), do: Enum.random(["title" | Enum.to_list(1..7)])

  defp part(%{c: %{kind: :translation}}),
    do: Enum.random(["title", "subtitle", 1, 2, 3, 3] ++ @cells ++ @shots ++ @named ++ @quotes)

  defp part(_w), do: Enum.random(["title", "subtitle", 1, 2, 3, 3])

  ## The entries, each with two revisions that aren't what it is now

  defp entry(c, :note) do
    note = Repo.insert!(%Note{title: "Title", subtitle: "Subtitle"})
    for n <- 1..2, do: {:ok, _} = Revisions.create_revision(%{note | title: "Title #{n}"}, c.ann, false)

    Map.merge(c, %{
      schema: Note,
      id: note.id,
      singular: "note",
      form: "note_form",
      path: "/admin/rich-notes/update/#{note.id}/plain",
      fields: ~w(title subtitle)
    })
  end

  defp entry(c, :article) do
    article = article!(c, "Title", :en, ~w(one two three))
    with_revisions(c, article.id, ~w(title subtitle), ~w(one two three))
  end

  # It opens with its first blocks, and the others follow
  defp entry(c, :long) do
    names = ~w(one two three) ++ Enum.map(4..21, &"b#{&1}")
    article = article!(c, "Title", :en, names)
    with_revisions(c, article.id, ~w(title subtitle), names)
  end

  # The source has got a block and another year since. Its first block has a table and
  # pictures.
  defp entry(c, :translation) do
    c = put_in(c.fixtures[:table_module], table_module(c))
    images = for _ <- @shots, do: Factory.insert(:image, creator_id: c.ann.id, status: :processed).id
    c = put_in(c.fixtures[:images], images)

    page =
      Factory.insert(:page,
        creator: c.ann,
        title: "Related",
        uri: "related-#{System.unique_integer([:positive])}",
        language: :en
      )

    {:ok, related} = Brando.Content.create_identifier(Brando.Pages.Page, page)
    c = put_in(c.fixtures[:related], related)
    source = article!(c, "Tittel", :no, ~w(en to))
    change_quotes(source, "sitat")
    {:ok, target} = Translations.create_target(Article, source.id, :en, c.ann)
    c = with_revisions(c, target.id, ~w(title subtitle year), ~w(one two new))
    [one | _] = EditSession.saved_rows(Article, target.id).blocks
    set_text(one, "<p>one</p>")
    block!(c, source, "new", 2)
    {:ok, _} = SyncTest.update_article(source.id, %{year: 2024}, c.ann)
    Map.put(c, :source, source.id)
  end

  # One whose source has got a container too, with three blocks in it. They count as the
  # others: a document has the blocks with a text, in the order they are on the page.
  defp entry(c, :boxes) do
    %{fixtures: %{text_module: module}} = c = entry(c, :translation)
    names = ~w(in1 in2 in3)
    Process.put(:names, Process.get(:names) ++ names)
    children = for {name, n} <- Enum.with_index(names), do: child(module, c.source, name, n)
    params = %{"uid" => "box-#{c.source}", "type" => "container", "source" => to_string(Article.Blocks)}
    box = %Block{} |> Block.recursive_block_changeset(Map.put(params, "children", children), c.ann) |> Repo.insert!()
    Repo.insert!(%Article.Blocks{entry_id: c.source, block_id: box.id, sequence: 3})
    Translations.source_saved(%Article{id: c.source})
    Map.merge(c, %{kind: :translation, box: true})
  end

  defp child(module, entry, name, n) do
    data = %{"type" => "text", "data" => %{"text" => "<p>#{name}</p>"}}

    %{
      "uid" => "#{name}-#{entry}",
      "type" => "module",
      "module_id" => module.id,
      "source" => to_string(Article.Blocks),
      "refs" => [%{"uid" => "#{name}-ref-#{entry}", "name" => "body", "data" => data}],
      "sequence" => n
    }
  end

  defp set_text(%{block: %{refs: [ref | _]}} = join, text) do
    %{block: %{refs: [changed | _]}} = texted(join, text)
    ref |> Changeset.change(data: changed.data) |> Repo.update!()
  end

  defp change_quotes(%{quotes: quotes} = article, text) do
    quotes = if quotes == [], do: for(_ <- @quotes, do: %Quote{uid: Brando.Utils.generate_uid()}), else: quotes
    quotes = for {row, n} <- Enum.with_index(quotes, 1), do: Changeset.change(row, text: "#{text} #{n}")
    article |> Changeset.change() |> Changeset.put_embed(:quotes, quotes) |> Repo.update!()
  end

  defp change_note(c, block, text),
    do: block |> Changeset.change(identifier_metas: %{note_key(c) => %{"note" => text}}) |> Repo.update!()

  defp change_named(c, %{block: %{refs: [_body, _photos, ref]} = block}, text) do
    ref
    |> Changeset.change(data: %{ref.data | data: %{ref.data.data | values: %{"ingress_77" => text}}})
    |> Repo.update!()

    change_note(c, block, text)
  end

  defp change_shots(%{block: %{refs: [_body, %{data: %{data: data} = photos} = ref, _embed]}}, text) do
    titles = for {shot, n} <- Enum.with_index(data.gallery_object_overrides, 1), do: %{shot | title: "#{text} #{n}"}
    data = %{photos | data: %{data | gallery_object_overrides: titles}}
    ref |> Changeset.change(data: data) |> Repo.update!()
  end

  defp article!(c, title, language, blocks) do
    article = %Article{title: title, subtitle: "Subtitle", slug: "title", language: language, status: :draft, year: 2020}
    article = Repo.insert!(%{article | creator_id: c.ann.id})
    for {uid, n} <- Enum.with_index(blocks), do: block!(c, article, uid, n)
    article
  end

  defp table_module(c) do
    template =
      Repo.insert!(%Brando.Content.TableTemplate{uid: "cells-#{System.unique_integer([:positive])}", name: "Cells"})

    name = %{type: :string, key: "name", label: %{"en" => "Name"}, table_template_id: template.id, sequence: 0}
    Repo.insert!(struct!(Brando.Content.Var, name))

    refs = [
      ProposalFixtures.ref("body", %{type: "text", data: %{text: "Default body"}}),
      ProposalFixtures.ref("photos", %{type: "gallery", data: %{}}),
      ProposalFixtures.ref("embed", html("Ingress"))
    ]

    loop =
      "{% ref refs.body %}{% ref refs.photos %}{% ref refs.embed %}{% for row in table_rows %}{{ row.name }}{% endfor %}"

    picks = [
      datasource: true,
      datasource_module: inspect(Article),
      datasource_type: :selection,
      datasource_query: "picked"
    ]

    ProposalFixtures.module!(c.ann, "Cells", loop, [refs: refs, table_template_id: template.id] ++ picks)
  end

  defp rows("en") do
    for {value, n} <- Enum.with_index(["first cell", "second cell"]) do
      var = %{"type" => "string", "key" => "name", "label" => "Name", "value" => value}
      %{"sync_uid" => "row#{n}", "sequence" => n, "vars" => [var]}
    end
  end

  defp rows(_uid), do: []

  defp html(text) do
    params = [%{"key" => "ingress_77", "label" => "Ingress", "type" => "text"}]

    %{
      "type" => "html",
      "data" => %{"text" => "{{ ingress_77 }}", "params" => params, "values" => %{"ingress_77" => text}}
    }
  end

  defp related("en", %{fixtures: %{related: %{id: id}}}), do: [%{"identifier_id" => id, "sequence" => 0}]
  defp related(_uid, _c), do: []

  defp note_key(%{fixtures: %{related: related}}), do: "Brando.Pages.Page_#{related.entry_id}"

  defp photos("en", %{fixtures: %{images: images}}) do
    shots = for id <- images, do: %{"uid" => "shot-#{id}", "image_id" => id}
    title = %{"object_type" => "image", "title" => "Bilde", "use_default_title" => false}
    titles = for %{"uid" => uid, "image_id" => id} <- shots, do: Map.merge(title, %{"uid" => uid, "object_id" => "#{id}"})
    gallery = %{"config_target" => "default", "gallery_objects" => shots}
    data = %{"type" => "gallery", "data" => %{"gallery_object_overrides" => titles}}

    [
      %{"uid" => Brando.Utils.generate_uid(), "name" => "photos", "data" => data, "gallery" => gallery},
      %{"uid" => Brando.Utils.generate_uid(), "name" => "embed", "data" => html("Ingress")}
    ]
  end

  defp photos(_uid, _c), do: []

  defp block!(c, article, uid, sequence) do
    data = %{"type" => "text", "data" => %{"text" => "<p>#{uid}</p>"}}
    rows = rows(uid)

    params = %{
      "uid" => "#{uid}-#{article.id}",
      "type" => "module",
      "module_id" => if(rows == [], do: c.fixtures.text_module.id, else: c.fixtures.table_module.id),
      "source" => to_string(Article.Blocks),
      "refs" => [%{"uid" => "#{uid}-ref-#{article.id}", "name" => "body", "data" => data} | photos(uid, c)],
      "table_rows" => rows,
      "block_identifiers" => related(uid, c)
    }

    block = %Block{} |> Block.recursive_block_changeset(params, c.ann) |> Repo.insert!()
    if rows != [], do: change_note(c, block, "Merknad")
    Repo.insert!(%Article.Blocks{entry_id: article.id, block_id: block.id, sequence: sequence})
  end

  # The first has another title and another first text, the second another order too
  defp with_revisions(c, id, fields, names) do
    article = Article |> Repo.get!(id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
    Process.put(:names, names)
    Process.put(:blocks, article.entry_blocks |> Enum.map(& &1.block.uid) |> Enum.zip(names) |> Map.new())
    [first, second | rest] = article.entry_blocks

    for {n, blocks} <- [
          {1, [texted(first, "<p>first of 1</p>"), second | rest]},
          {2, [texted(second, "<p>second of 2</p>"), texted(first, "<p>first of 2</p>") | rest]}
        ] do
      blocks = for {block, n} <- Enum.with_index(blocks), do: %{block | sequence: n}
      {:ok, _} = Revisions.create_revision(%{article | title: "Title #{n}", entry_blocks: blocks}, c.ann, false)
    end

    c = Map.merge(c, %{schema: Article, id: id, singular: "article", form: "article_form"})
    Map.merge(c, %{path: "/admin/articles/update/#{id}", fields: fields})
  end

  defp texted(%{block: %{refs: [ref | photos]} = block} = join, text) do
    ref = %{ref | data: put_in(ref.data, [Access.key(:data), Access.key(:text)], text)}
    %{join | block: %{block | refs: [ref | photos]}}
  end

  ## What there is
  #
  #   * `tabs`, `shows`: the open pages, and which document each shows: `:entry` or a copy;
  #   * `ghosts`: processes the server hasn't noticed are without a page;
  #   * `saved`: the document that is stored, with the uids its blocks have, and `ever`
  #     the texts that were at some time;
  #   * `version`: a translation with what its source has got, as its session has it: the
  #     one there was when that began, or at the last write;
  #   * `ops`: what is unsaved in the entry, by part;
  #   * `copies`: what each has of its `own`, what was saved (`before`) and unsaved
  #     (`seen`) in the entry when it was opened, and whether it is `over`. One in which
  #     nobody has typed is its revision again once its session has ended (`closed?`). What
  #     has been saved with the same in it as the copy (`same`) follows the entry since,
  #     and `perhaps` has what it can have or not;
  #   * `typed`: the texts that must be somewhere, and `texts` all there were;
  #   * `focus`: the input each is in, by its part, and what they have typed there. LiveView
  #     leaves it as it is, so it doesn't show what a colleague types in it meanwhile;
  #   * `offline`, `offered`: what a page was given without a connection, and what can
  #     come of a draft;
  #   * `unsure`: what the entry can still have after a save, or not;
  #   * `link`: what the last proposal took out of the entry, and `uids` the block that a name
  #     was of when the entry was looked at last. `away` has what somebody had unsaved in one
  #     that is gone, until they answer what they are asked about it. What is put `back` is
  #     another block, which stays when a revision brings the stored one.
  defp world(c) do
    w = %{
      c: c,
      n: 0,
      tabs: %{ann: nil, ann2: nil, bob: nil},
      shows: %{},
      ghosts: [],
      saved: stored(c),
      saved_uids: saved_uids(c),
      version: version(c),
      ever: MapSet.new(),
      ops: %{},
      copies: %{},
      revisions: %{},
      typed: %{},
      texts: %{},
      offline: %{},
      offered: %{},
      focus: %{},
      unsure: [],
      link: nil,
      uids: %{},
      away: %{},
      back: []
    }

    w |> know_revisions() |> open(:bob) |> open(:ann) |> quiet() |> looked_at()
  end

  defp know_revisions(%{c: c} = w) do
    {:ok, revisions} = Revisions.list_revision_metadata(c.schema, c.id)

    for %{revision: number} <- revisions, not is_map_key(w.revisions, number), reduce: w do
      w ->
        {:ok, {_, {_, entry}}} = Revisions.get_revision(c.schema, c.id, number)
        uids = for %{uid: uid} <- texts_in(Map.get(entry, :entry_blocks)), do: uid
        put_in(w.revisions[number], c |> as_document(entry) |> Map.put(:uids, uids))
    end
  end

  # A document is the values of the fields, the texts of the blocks, and their order:
  # nil when more than one is right
  defp stored(c) do
    entry = Repo.get!(c.schema, c.id)
    entry = if c.kind == :note, do: entry, else: %{entry | entry_blocks: EditSession.saved_rows(Article, c.id).blocks}
    as_document(c, entry)
  end

  defp version(%{kind: :translation} = c) do
    if pending = Translations.editor_state(Article, c.id).pending do
      entry = Article |> Repo.get!(c.id) |> Repo.preload(Brando.Blueprint.preloads_for(Article))
      version = Translations.pending_content(pending, entry)

      # A block of the source's is called what it is there
      for %{uid: uid, sync_uid: source} <- texts_in(version.entry_blocks), is_nil(name(uid)) do
        [name | _] = String.split(source, "-")
        Process.put(:blocks, Map.put(Process.get(:blocks), uid, name))
      end

      as_document(c, version)
    end
  end

  defp version(_c), do: nil

  defp saved_uids(%{kind: :note}), do: MapSet.new()
  defp saved_uids(c), do: MapSet.new(texts_in(EditSession.saved_rows(Article, c.id).blocks), & &1.uid)

  # The blocks with a text: those in a container, in place of that
  defp texts_in(nil), do: []
  defp texts_in(rows), do: Enum.flat_map(rows, &with_text(&1.block))

  defp with_text(%{type: :container, children: children}),
    do: children |> Enum.sort_by(& &1.sequence) |> Enum.flat_map(&with_text/1)

  defp with_text(block), do: [block]

  defp as_document(c, entry) do
    fields = Map.new(c.fields, &{&1, to_string(Map.get(entry, String.to_existing_atom(&1)))})
    blocks = texts_in(Map.get(entry, :entry_blocks))
    quotes = for row <- Map.get(entry, :quotes) || [], do: row.text
    texts = for block <- blocks, do: {block.uid, hd(block.refs).data.data.text}
    fields |> with_places(c, in_blocks(c, blocks) ++ [quotes]) |> named_document(texts)
  end

  defp in_blocks(c, blocks) do
    cells =
      for %{table_rows: [_ | _] = rows} <- blocks, %{vars: [cell]} <- Enum.sort_by(rows, & &1.sequence), do: cell.value

    shots =
      for %{refs: [_body, photos, _embed]} <- blocks, shot <- photos.data.data.gallery_object_overrides, do: shot.title

    named =
      for %{refs: [_body, _photos, embed], identifier_metas: metas} <- blocks,
          text <- [embed.data.data.values["ingress_77"], metas[note_key(c)]["note"]],
          do: text

    [cells, shots, named]
  end

  # Nil for a row that is gone
  defp with_places(fields, %{kind: :translation}, places) do
    for {names, values} <- Enum.zip([@cells, @shots, @named, @quotes], places),
        {name, n} <- Enum.with_index(names),
        into: fields,
        do: {name, Enum.at(values, n)}
  end

  defp with_places(fields, _c, _places), do: fields

  defp named_document(fields, blocks) do
    texts = for {_uid, text} <- blocks, do: text
    order = names(blocks)
    # `all`: two blocks can have one name
    %{fields: fields, texts: order |> Enum.zip(texts) |> Map.new(), order: order, all: texts}
  end

  defp shown(w, who, uids \\ nil) do
    html = EditorTab.document(w.tabs[who])
    entry = html |> form_params("##{w.c.form}_form") |> Map.fetch!(w.c.singular)
    uids = uids || uids(w, who)
    blocks = for uid <- uids, do: {uid, block_params(html, uid)}

    cells =
      for {_uid, params} <- blocks,
          {_n, row} <- Enum.sort(get_in(params, ["entry_block", "block", "table_rows"]) || %{}),
          do: row["vars"]["0"]["value"]

    shots =
      for {_uid, %{"entry_block" => %{"block" => %{"refs" => %{"1" => photos}}}}} <- blocks,
          titles = get_in(photos, ["data", "data", "gallery_object_overrides"]),
          image <- w.c.fixtures.images,
          do: titles |> title_of(image) |> elem(1) |> Map.fetch!("title")

    named =
      for {_uid, %{"entry_block" => %{"block" => %{"refs" => %{"2" => embed}} = block}}} <- blocks,
          text <- [get_in(embed, ~w(data data values ingress_77)), block["identifier_metas"][note_key(w.c)]["note"]],
          do: text

    quotes = for row <- FormRows.rows(entry, "quotes"), do: row["text"]

    entry
    |> Map.take(w.c.fields)
    |> with_places(w.c, [cells, shots, named, quotes])
    |> named_document(for({uid, params} <- blocks, do: {uid, get_in(params, text_path())}))
  end

  # Somebody took a block out, two copies of revisions that have it were opened, and one of
  # them is saved: the other has its own beside that.
  defp own_uids(w, who) do
    own = MapSet.new(uids(w, who)) |> MapSet.difference(w.saved_uids) |> MapSet.new(&name/1)
    Enum.reject(uids(w, who), &(&1 in w.saved_uids and name(&1) in own))
  end

  defp twice(names), do: names -- Enum.uniq(names)

  defp uids(w, who) do
    html = EditorTab.document(w.tabs[who])
    forms = Floki.find(html, "form[id^='entry_block_form-'], form[id^='child_block_form-']")

    for id <- Floki.attribute(forms, "id"),
        [_form, uid] = String.split(id, "_form-"),
        # A container has no text
        w.c[:box] == nil or get_in(block_params(html, uid), text_path()) != nil,
        do: uid
  end

  # As those of a block that is in no other
  defp block_params(html, uid) do
    if Floki.find(html, "#child_block_form-#{uid}") == [],
      do: form_params(html, "#entry_block_form-#{uid}"),
      else: %{"entry_block" => %{"block" => form_params(html, "#child_block_form-#{uid}")["child_block"]}}
  end

  # A block is called what it was at first. One that was taken out comes back under
  # another uid, and says which it was. What a translation has from its source has another
  # each time. It is the one that isn't there and has had its text, or else the first that isn't.
  defp name(uid), do: Map.get(Process.get(:blocks), uid)

  defp names(blocks) do
    for {uid, text} <- blocks, is_nil(name(uid)) do
      left = Process.get(:names) -- Enum.map(blocks, &name(elem(&1, 0)))
      name = name(source(uid)) || Enum.find(left, List.first(left), &({&1, text} in Process.get(:texts)))
      Process.put(:blocks, Map.put(Process.get(:blocks), uid, name))
    end

    names = for {uid, _text} <- blocks, do: name(uid)
    Process.put(:texts, Enum.into(Enum.zip(names, Enum.map(blocks, &elem(&1, 1))), Process.get(:texts)))
    names
  end

  defp source(uid) do
    in_session = fn {_session, %{data: %{fields: fields}}} ->
      with %{blocks: %{state: state}} <- fields,
           true <- Ops.known?(state, uid),
           do: Ops.name(state, uid),
           else: (_ -> nil)
    end

    Enum.find_value(sessions(), in_session) || with(%{sync_uid: name} <- Repo.get_by(Block, uid: uid), do: name)
  end

  defp document(w, :entry), do: put_parts(w.version || w.saved, Map.new(w.ops, fn {part, op} -> {part, op.value} end))

  defp document(w, copy) do
    %{own: own, before: before, moved?: moved?} = w.copies[copy]
    document = put_parts(w.saved, own)
    moved? = moved? and before.order != document.order
    if moved? or List.keymember?(w.copies[copy].perhaps, :order, 0), do: %{document | order: nil}, else: document
  end

  # A document's parts are its fields, its texts, the blocks it hasn't and its order
  defp diff(from, to) do
    fields = for {field, value} <- to.fields, from.fields[field] != value, do: {{:field, field}, value}
    texts = for {name, text} <- to.texts, from.texts[name] != text, do: {{:text, name}, text}
    gone = for {name, _} <- from.texts, not is_map_key(to.texts, name), do: {{:gone, name}, true}
    order = if Enum.filter(from.order, &is_map_key(to.texts, &1)) == to.order, do: [], else: [{:order, to.order}]
    Map.new(fields ++ texts ++ gone ++ order)
  end

  defp put_parts(document, parts) do
    gone = for {{:gone, name}, _} <- parts, do: name
    fields = for {{:field, field}, value} <- parts, into: document.fields, do: {field, value}
    texts = for {{:text, name}, text} <- parts, into: document.texts, do: {name, text}
    texts = Map.drop(texts, gone)
    order = for name <- Map.new(parts)[:order] || document.order || [], is_map_key(texts, name), do: name
    known? = Map.get(Map.new(parts), :order, document.order) != nil and length(order) == map_size(texts)
    %{fields: fields, texts: texts, order: if(known?, do: order)}
  end

  defp value(document, {:field, field}), do: document.fields[field]
  defp value(document, {:text, name}), do: document.texts[name]
  defp value(document, {:gone, name}), do: not is_map_key(document.texts, name)

  ## Steps

  # The world after a step, nil when it can't be taken
  defp take(w, step) do
    before = Process.get(:steps)
    Process.put(:steps, before ++ [step])
    Process.put(:told, [])
    listed = work_list(w.c)

    case step(%{w | n: w.n + 1}, step) do
      nil ->
        Process.put(:steps, before)
        nil

      w ->
        w = if arrives?(w, step), do: versioned(w), else: w
        w = if match?({_, :type, _, :unheard}, step), do: quiet(w, false), else: w |> quiet() |> answered(step) |> left()
        # Whoever comes to a copy that is over settles it in the entry once more
        w = if Enum.any?(told(), &(&1 =~ "This working copy has been saved")), do: versioned(w), else: w
        w |> looked_at() |> tap(&accounted/1) |> tap(&translated(&1, listed))
    end
  end

  # A proposal can be undone before anybody answers
  defp answered(w, {:site, _, _}), do: w
  defp answered(w, {:site, _}), do: w
  defp answered(w, _step), do: %{put_back(w) | away: %{}}

  # Who is told that a block with something of theirs in it is gone puts it back, but for
  # what a revision has replaced, which they let go of
  defp put_back(w) do
    button = "[data-testid=taken-out] button[phx-click=put_back]"

    asked = for {_who, %{online?: true} = tab} <- w.tabs, has_element?(tab.view, button), do: tab
    w = Enum.reduce(asked, w, &answer_one(&2, &1, tab_uid(&1, button)))
    if asked == [], do: w, else: w |> quiet() |> put_back()
  end

  defp tab_uid(tab, button), do: tab |> EditorTab.document() |> Floki.attribute(button, "phx-value-uid") |> hd()

  defp answer_one(w, tab, uid) do
    # A container has no name here. What is in it has.
    in_it? = if name = name(uid), do: &(&1 == name), else: &(String.starts_with?(&1, "in") or &1 in Process.get(:in_box))
    of = fn ops, kind -> Map.filter(ops, &(match?({{^kind, _}, _}, &1) and in_it?.(elem(elem(&1, 0), 1)))) end
    away = of.(w.away, :text)
    theirs? = away != %{} or of.(w.ops, :text) != %{}
    EditorTab.push(tab, if(theirs?, do: "put_back", else: "leave_out"), %{"uid" => uid})
    ops = if theirs?, do: Map.drop(w.ops, Map.keys(of.(w.ops, :gone))), else: w.ops
    # In one that is there again it goes over what somebody has typed there since
    over = for {{:text, _} = part, _op} <- away, text = value(document(w, :entry), part), do: text
    w = let_go(w, fn text, _typed -> text in over end)
    back = for {{:text, name}, _op} <- away, do: name
    %{w | ops: Map.merge(ops, Map.new(away, fn {part, op} -> {part, op(w, op.value)} end)), back: back ++ w.back}
  end

  # A page that comes to the entry brings the version its source has made by then. One at a
  # copy's address is told from that (`looked_at/1`).
  defp arrives?(w, step) do
    who = elem(step, 0)

    elem(step, 1) in [:open, :reload, :online, :back] and w.shows[who] in [:entry, {:anew, :entry}] and
      not (w.tabs[who].path =~ "copy=")
  end

  # A session ends as in a crash. What an open copy has seen in the entry can be there
  # again as something new then. A page that only shows the entry brings nothing of what
  # others have unsaved into the next session: that can be in their drafts alone.
  defp step(w, {:crash, :entry}) do
    if session = EditSession.whereis(EditSession.ref(w.c.schema, w.c.id)) do
      kill_session(session)
      w = %{w | copies: Map.new(w.copies, fn {id, copy} -> {id, %{copy | sure?: false}} end)}
      w = versioned(w)
      unsure = for {part, op} <- w.ops, part != :order, do: {part, op.value}
      if edited?(w), do: w, else: %{w | ops: w.ops |> Map.take([:order]) |> any_order(), unsure: w.unsure ++ unsure}
    end
  end

  defp step(w, {:crash, who}) do
    with false <- w.shows[who] in [nil, :entry],
         %{online?: true} = tab <- w.tabs[who],
         pid when is_pid(pid) <- session_of(tab) do
      kill_session(pid)
      w
    else
      _ -> nil
    end
  end

  defp step(%{ghosts: ghosts} = w, {:server, :notices}) do
    if ghosts != [] do
      for view <- ghosts, Process.alive?(view.pid), do: kill_live(view)
      left(%{w | ghosts: []})
    end
  end

  # The time that the sessions wait for their editors is over
  defp step(w, {:server, :waits}), do: if(out_of_time(), do: left(w))

  # An answer to what there is to translate, given elsewhere, is saved with what the source
  # has got
  defp step(%{c: %{kind: :translation}} = w, {:server, :answers}) do
    {:ok, %{entry: entry}} = Translations.save_work(Article, w.c.id, %{texts: %{}}, w.c.ann)
    EditSession.sync_saved(entry)
    %{stored_now(w, stored(w.c)) | unsure: w.unsure}
  end

  # Whoever had something in the block is told. It comes back as it was stored when the
  # proposal is undone, which nobody does who sees the block that somebody put back.
  defp step(%{c: %{kind: kind}} = w, {:site, :without, n}) when kind in [:article, :long] do
    case EditSession.saved_rows(Article, w.c.id).blocks do
      [_, _ | _] = links ->
        link = Enum.at(links, rem(n - 1, length(links)))
        Repo.delete_all(from j in Article.Blocks, where: j.id == ^link.id)
        written_outside(%{w | link: link})

      _ ->
        nil
    end
  end

  defp step(%{link: %{block: %{uid: uid}} = link} = w, {:site, :undoes}) do
    if uid not in w.saved_uids and is_nil(value(document(w, :entry), {:text, name(uid)})) do
      Repo.insert!(struct!(Article.Blocks, Map.take(link, [:id, :entry_id, :block_id, :sequence])))
      written_outside(%{w | link: nil})
    end
  end

  # The source gets a block, loses its last, or the last row of its table, has another
  # text in a block that isn't translated, or another title and year. An open translation
  # has it at once.
  defp step(%{c: %{kind: :translation}} = w, {:source, what}) do
    if changed_source?(w, what) do
      Translations.source_saved(%Article{id: w.c.source})
      versioned(w)
    end
  end

  # On a node that is being replaced nobody hears of it. The translation has it with the
  # next write, or as the next page comes.
  defp step(%{c: %{kind: :translation}} = w, {:source, what, :unheard}) do
    if changed_source?(w, what) do
      {:ok, _} = Translations.sync_group(Translations.get_member(Article, w.c.source).group_id)
      # What the blocks are called that it has now
      version(w.c)
      w
    end
  end

  defp step(w, {who, :open}), do: if(is_nil(w.tabs[who]), do: open(w, who))

  # The address of the copy in her other tab
  defp step(w, {who, :beside}) do
    other = if who == :ann, do: :ann2, else: :ann
    if (is_nil(w.tabs[who]) and w.tabs[other]) && w.shows[other] != :entry, do: open(w, who, w.tabs[other].path)
  end

  # The address of a copy that Ann shows gives him his own, which replaces nothing in the
  # entry. He can have left it there, or saved it.
  defp step(w, {:bob, :follow}) do
    with of when of != nil <- Enum.find_value([:ann, :ann2], &(is_map_key(w.copies, w.shows[&1]) && w.shows[&1])),
         %{id: id, number: number} = hers when hers.by == :ann <- w.copies[of] do
      w = if w.tabs.bob, do: close(w, :bob, :noticed), else: w
      theirs? = Enum.any?(w.copies, fn {_of, copy} -> copy.id == id and copy.by == :bob end)
      w = if theirs?, do: w, else: put_in(w.copies[{:copy, w.n}], copy(w, :bob, number, id, []))
      w |> open(:bob, "#{w.c.path}?revision=#{number}&copy=#{id}") |> anew(:bob)
    else
      _ -> nil
    end
  end

  defp step(w, {who, action}) when who not in [:server, :source],
    do: with(%{} = tab <- w.tabs[who], do: act(w, who, tab, action))

  defp step(w, {who, action, how}), do: with(%{} = tab <- w.tabs[who], do: act(w, who, tab, action, how))
  defp step(w, {who, action, a, b}), do: with(%{} = tab <- w.tabs[who], do: act(w, who, tab, action, {a, b}))

  # `heard`: the page hears that it is stored before anybody goes on
  defp act(w, who, tab, :type, {part, heard}) do
    with {part, form, path} <- input(w, who, part), true <- edits?(tab, form) do
      in_part = &if(match?({:text, _}, part), do: "<p>#{&1}</p>", else: &1)
      text = "#{who} #{String.pad_leading("#{w.n}", 2, "0")}"
      value = if is_map_key(w.texts, in_part.(text)), do: in_part.(text <> " again"), else: in_part.(text)
      if heard == :unheard and tab.online?, do: write_later(session_of(tab))
      w = w |> put_tab(who, EditorTab.type(tab, form, path, value)) |> typed(who, part, value)
      w = put_in(w.focus[who], {part, value})
      if tab.online?, do: edited(w, who, part, value), else: put_in(w.offline[who].typed[part], value)
    else
      _ -> nil
    end
  end

  defp act(_w, _who, %{online?: false}, _action, _how), do: nil

  # Somebody types something, and what was there again. Where that is what is stored it is
  # nobody's. What a pending version has there is theirs until a save: it can stay where
  # something else comes.
  defp act(w, who, tab, :type_back, part) do
    with :entry <- w.shows[who],
         {place, form, path} when not is_map_key(w.ops, place) <- input(w, who, part),
         true <- edits?(tab, form) do
      was = w |> shown(who) |> value(place)
      tab = Enum.reduce(["nothing", was], tab, &EditorTab.type(&2, form, path, &1))
      w = let_go(w, fn _text, typed -> {typed.by, typed.of, typed.part} == {owner(who), :entry, place} end)
      unsure = if value(w.saved, place) == was, do: w.unsure, else: [{place, was} | w.unsure]
      w = %{w | focus: Map.delete(w.focus, who), unsure: unsure}
      put_tab(w, who, EditorTab.blur(tab))
    else
      _ -> nil
    end
  end

  # The source changes, once the save has collected what there is
  defp act(w, who, tab, :save, {:source, _what} = step),
    do: if(w.shows[who] == :entry, do: saved(w, who, tab, &(step(&1, step) || &1)))

  # Somebody types something then, which this page hears of when its save is over
  defp act(w, who, tab, :save, {:behind, other, part}) do
    if w.tabs[other] && w.tabs[other].online? && {w.shows[who], w.shows[other]} == {:entry, :entry},
      do: saved(w, who, tab, &unheard(&1, who, fn w -> act(w, other, w.tabs[other], :type, {part, :heard}) || w end))
  end

  # Somebody types something then, and can save it too
  defp act(w, who, tab, :save, meanwhile) do
    {other, part} = if match?({_, :save, _}, meanwhile), do: {elem(meanwhile, 0), elem(meanwhile, 2)}, else: meanwhile
    saves? = tuple_size(meanwhile) == 3

    type = fn w -> act(w, other, w.tabs[other], :type, {part, :heard}) || w end
    save = fn w -> if(saves?, do: act(w, other, w.tabs[other], :save)) || w end

    if w.tabs[other] && w.tabs[other].online? && {w.shows[who], w.shows[other]} == {:entry, :entry},
      do: saved(w, who, tab, &(&1 |> type.() |> save.()))
  end

  # The source changes something while somebody is in an input, and they type there then. It
  # went on showing what it did, and does so after a save or a crash, where they type on.
  defp act(w, who, tab, :type_on, {{part, what}, then}) do
    with :entry <- w.shows[who],
         {place, form, path} when not is_map_key(w.ops, place) <- input(w, who, part),
         true <- edits?(tab, form) do
      on = held(tab)
      focus(tab, form, path, "focus", "block_focused")
      w = w |> step({:source, what}) |> Kernel.||(w) |> quiet()
      w = act(w, who, w.tabs[who], :type, {part, :heard}) || w
      w = quiet(if(then == :save, do: act(w, who, w.tabs[who], :save), else: step(w, {:crash, :entry})) || w)
      w = act(w, who, w.tabs[who], :type, {part, :heard}) || w
      focus(w.tabs[who], form, path, "blur", "block_blurred")

      %{
        w
        | texts: Map.new(w.texts, fn {text, typed} -> {text, if(typed.n == w.n, do: %{typed | on: on}, else: typed)} end)
      }
    else
      _ -> nil
    end
  end

  defp act(w, who, tab, :offline, server) do
    ghosts = if server == :unnoticed, do: [tab.view | w.ghosts], else: w.ghosts
    was = put_parts(document(w, w.shows[who]), List.wrap(w.focus[who]))
    w = put_in(w.offline[who], %{typed: %{}, was: was})
    left(put_tab(%{w | ghosts: ghosts}, who, EditorTab.lose(tab, server)))
  end

  defp act(w, who, tab, :reload, server), do: if(not tab.waiting?, do: w |> close(who, server) |> open(who, tab.path))

  # Its editor is asked first
  defp act(w, who, tab, :revision, n) do
    if edits?(tab, "#{w.c.form}_form") do
      {number, revision} = revision(w, n)
      # Blocks with one text are called in the order the revision has them
      Process.put(:names, Enum.uniq((revision.order || []) ++ Process.get(:names)))
      tab = to_revision(tab, number)
      %{"copy" => id} = address(tab)
      copy = copy(w, owner(who), number, id, seen(w, w.shows[who]))
      # What the copy they come from has seen can be something new by now, and is for this one
      w = put_in(w.copies[{:copy, w.n}], %{copy | sure?: w.shows[who] == :entry or w.copies[w.shows[who]].sure?})
      %{w | focus: Map.delete(w.focus, who)} |> put_tab(who, tab) |> put_in([:shows, who], {:copy, w.n})
    end
  end

  defp act(w, who, tab, :activate, n) do
    if edits?(tab, "#{w.c.form}_form") do
      {number, revision} = revision(w, n)
      drawer(EditorTab.blur(tab), "activate_revision", %{"value" => number})
      activated(%{w | focus: Map.delete(w.focus, who)}, w.shows[who], revision)
    end
  end

  defp act(%{c: %{kind: kind}, shows: %{bob: :entry}} = w, :bob, _tab, action, how)
       when kind in [:article, :long] and action in [:insert, :move, :delete] do
    n = if is_tuple(how), do: elem(how, 0), else: how
    %{order: order} = shown(w, :bob)
    change_blocks(w, action, how, order, Enum.at(order, n - 1))
  end

  defp act(_w, _who, _tab, _action, _how), do: nil

  defp act(w, who, %{online?: false} = tab, :online) do
    typed =
      for {{:field, field}, value} <- w.offline[who].typed,
          {_part, form, path} <- [input(w, who, field)],
          form == "#{w.c.form}_form",
          into: %{},
          do: {path, value}

    drafts = kept(w, owner(who))

    offered =
      for {value, %{of: :entry, by: by} = typed} <- w.texts, by == owner(who), drafts =~ value, do: {typed.part, value}

    w |> put_tab(who, EditorTab.return(tab, typed)) |> put_in([:offered, who], offered) |> anew(who)
  end

  defp act(_w, _who, tab, action) when action == :online or not tab.online?, do: nil

  # The page asks before it lets go of what isn't stored
  defp act(w, who, tab, :close), do: if(not tab.waiting?, do: close(w, who, :noticed))

  defp act(w, who, tab, :back),
    do: if(w.shows[who] != :entry and not tab.waiting?, do: w |> close(who, :noticed) |> open(who))

  # A button beside what is on offer
  defp act(w, who, %{view: view} = tab, :saved_version) do
    if w.c.kind != :note and has_element?(view, @offers) do
      EditorTab.push(tab, "draft_open", %{})
      view |> element("#{@panel} button[phx-click=draft_clean]") |> render_click()
      anew(w, who)
    end
  end

  defp act(w, who, %{view: view}, :claim) do
    if has_element?(view, @claim) do
      view |> element(@claim) |> render_click()
      w |> until(&edits?(&1.tabs[who], "#{w.c.form}_form")) |> anew(who)
    end
  end

  defp act(w, who, %{view: view} = tab, :restore) do
    if who != :bob and has_element?(view, @offers) do
      EditorTab.push(tab, "draft_open", %{})
      panel = view |> element(@panel) |> render()
      offered = for {value, %{part: part}} <- w.texts, panel =~ words(value), do: {part, value}

      if has_element?(view, "#{@panel} button[phx-click=draft_restore]") do
        view |> element("#{@panel} button[phx-click=draft_restore]") |> render_click()
        w |> put_in([:offered, who], offered) |> anew(who)
      end
    end
  end

  # The notice names what a colleague has in the place of what was typed offline
  defp act(w, who, %{view: view}, action) when action in [:use, :keep] do
    if has_element?(view, @typed_over) do
      view |> element("#{@typed_over} button[data-action=#{action}]") |> render_click()
      mine = for {value, %{of: :entry, by: by} = typed} <- w.texts, by == owner(who), do: {typed.part, value}
      if action == :use, do: w |> put_in([:offered, who], mine) |> anew(who), else: w
    end
  end

  defp act(w, who, tab, :save), do: saved(w, who, tab, & &1)

  # What comes of `fun` reaches the page of `who` once the message `:heard` does
  defp unheard(w, who, fun) do
    %{view: %{pid: pid}} = w.tabs[who]
    test = self()
    :sys.suspend(pid)
    w = fun.(w)
    for {other, %{online?: true} = tab} <- w.tabs, other != who, do: EditorTab.settle(tab)
    if session = EditSession.whereis(EditSession.ref(w.c.schema, w.c.id)), do: :sys.get_state(session)

    :sys.replace_state(pid, fn state ->
      send(test, {:unheard, pid, news([])})
      state
    end)

    :sys.resume(pid)
    w
  end

  defp news(news) do
    receive do
      {:edit_text, _session, _news} = new -> news([new | news])
      {:edit_session, _field, _news} = new -> news([new | news])
    after
      0 -> Enum.reverse(news)
    end
  end

  defp hear_late(w) do
    receive do
      {:unheard, pid, news} ->
        for new <- news, do: send(pid, new)
        hear_late(w)
    after
      0 -> w
    end
  end

  # `meanwhile` is what happens before the page answers with what it has
  defp saved(w, who, tab, meanwhile) do
    if edits?(tab, "#{w.c.form}_form") do
      settle(tab.view)
      shown = shown(w, who)
      had = {Map.keys(w.ops), newest(w, who)}
      w = w |> save(tab, meanwhile) |> hear_late() |> heard()
      stored = stored(w.c)
      shown = update_in(shown.fields, &Map.merge(&1, typed_meanwhile(w)))
      shown = with_came(shown, stored, came(shown, stored, w, had))
      w = if stored == shown, do: quiet(w), else: w

      cond do
        stored == shown and holds?(w, who) ->
          problem("#{who} saved, and the page still holds what was typed")

        stored == shown ->
          # The page stays, and its editor where they are
          %{written(w, w.shows[who], stored) | focus: w.focus}

        true ->
          problem("#{who} saved #{inspect(shown)}, and stored is #{inspect(stored)}")
      end
    end
  end

  # What the source has by now, also where nobody has heard of that
  defp newest(%{c: %{kind: :translation}} = w, who), do: if(w.shows[who] == :entry, do: version(w.c) || w.saved)
  defp newest(_w, _who), do: nil

  defp with_came(shown, _stored, []), do: shown

  defp with_came(shown, stored, came) do
    shown = put_parts(shown, came)
    # With two blocks of one name it isn't known
    shown = if shown.order, do: shown, else: %{shown | order: stored.order}
    if diff(shown, stored) == %{}, do: stored, else: shown
  end

  # What a colleague has saved meanwhile is in the save too. So can each place be as the source
  # has it by now, but for those that somebody has typed in (`had`). A row goes with what was
  # typed in it, which is in the draft then.
  defp came(shown, stored, w, {had, version}) do
    theirs = for {value, %{n: n, part: part}} when n == w.n <- w.texts, value in w.ever, do: {part, value}
    versions = if version, do: [version, w.version || w.saved], else: []

    source =
      for {part, value} <- diff(shown, stored),
          (part == :order and version != nil) or
            ((part not in had or is_nil(value)) and
               Enum.any?(versions, &(value(&1, part) == value))),
          do: {part, value}

    theirs ++ source
  end

  # The fields are read as the page answers, so what came in one is in the save
  defp typed_meanwhile(w),
    do:
      for(
        {{:field, name}, op} <- w.ops,
        op.id == w.n,
        name not in (@cells ++ @shots ++ @named),
        into: %{},
        do: {name, op.value}
      )

  # A session that ended before it had stored a push doesn't say of that. The next one says
  # it of the pushes it gets.
  defp holds?(w, who),
    do: w.tabs[who].waiting? and not Enum.any?(Process.get(:steps), &match?({:crash, _who}, &1))

  defp change_blocks(w, :insert, n, order, _name) do
    known = uids(w, :bob)
    send_blocks(w, event: "insert_block", sequence: n - 1, module_id: w.c.fixtures.text_module.id)
    w = until(w, &(uids(&1, :bob) -- known != []))
    [uid] = uids(w, :bob) -- known
    name = "added #{w.n}"
    Process.put(:blocks, Map.put(Process.get(:blocks), uid, name))
    Process.put(:names, Process.get(:names) ++ [name])
    ops = %{{:text, name} => op(w, "Default body"), :order => op(w, List.insert_at(order, n - 1, name))}
    %{w | ops: Map.merge(w.ops, ops)}
  end

  defp change_blocks(_w, _action, _how, _order, nil), do: nil

  defp change_blocks(w, :move, {n, by}, order, name) do
    if (n - 1 + by) in 0..(length(order) - 1)//1 do
      send_blocks(w, event: "move_block", uid: uid(w, name), by: by)
      put_in(w.ops[:order], op(w, order |> List.delete(name) |> List.insert_at(n - 1 + by, name)))
    end
  end

  # He lets go of what he had in it
  defp change_blocks(w, :delete, _n, [_, _ | _] = order, name) do
    if name not in twice(order), do: delete_block(w, name)
  end

  defp change_blocks(_w, :delete, _n, _order, _name), do: nil

  defp delete_block(w, name) do
    uid = uid(w, name)
    send_blocks(w, event: "delete_block", uid: uid)
    gone = Map.put(op(w, true), :uid, uid)
    w = %{w | ops: if(uid in w.saved_uids, do: Map.put(w.ops, {:gone, name}, gone), else: without(w.ops, name))}
    let_go(w, fn _value, typed -> {typed.by, typed.of, typed.part} == {:bob, :entry, {:text, name}} end)
  end

  # One that isn't saved is as if it never was
  defp without(%{order: %{value: [_ | _] = order}} = ops, name),
    do: ops |> Map.delete({:text, name}) |> put_in([:order, :value], List.delete(order, name))

  defp without(ops, name), do: Map.delete(ops, {:text, name})

  defp uid(w, name), do: Enum.find(uids(w, :bob), &(name(&1) == name))

  defp written_outside(%{unsure: unsure} = w) do
    EditSession.sync_saved(Repo.get!(Article, w.c.id))
    w = stored_now(w, stored(w.c))
    %{w | ops: any_order(w.ops), unsure: unsure ++ w.unsure}
  end

  ## The source

  defp changed_source?(w, what) do
    blocks = EditSession.saved_rows(Article, w.c.source).blocks
    if what != :takes or length(blocks) > 2, do: change_source(what, w, blocks)
  end

  defp change_source(:adds, w, blocks), do: block!(w.c, %{id: w.c.source}, "more#{w.n}", length(blocks))

  defp change_source(:grows, %{n: n, c: c}, blocks) do
    with %{block: box} <- Enum.find(blocks, &(&1.block.type == :container)) do
      Process.put(:in_box, ["more#{n}" | Process.get(:in_box)])
      params = child(c.fixtures.text_module, c.source, "more#{n}", length(box.children))
      %Block{} |> Block.recursive_block_changeset(Map.put(params, "parent_id", box.id), c.ann) |> Repo.insert!()
    end
  end

  defp change_source(:takes, _w, blocks), do: blocks |> List.last() |> Repo.delete!()
  defp change_source(:changes, w, blocks), do: blocks |> Enum.at(1) |> set_text("<p>source #{w.n}</p>")
  defp change_source(:shots, w, blocks), do: blocks |> hd() |> change_shots("Bilde #{w.n}")
  defp change_source(:named, w, blocks), do: change_named(w.c, hd(blocks), "Navngitt #{w.n}")
  defp change_source(:quotes, w, _blocks), do: Article |> Repo.get!(w.c.source) |> change_quotes("sitat #{w.n}")

  defp change_source(:cuts, _w, blocks),
    do: hd(blocks).block.table_rows |> Enum.drop(1) |> Enum.each(&Repo.delete!/1)

  defp change_source(:renames, w, _blocks),
    do: Article |> Repo.get!(w.c.source) |> Changeset.change(title: "Tittel #{w.n}", year: w.n) |> Repo.update!()

  ## What a step does to the documents

  defp op(w, value), do: %{value: value, id: w.n}
  defp any_order(ops), do: if(ops[:order], do: put_in(ops[:order].value, nil), else: ops)

  # A copy as it is opened. `seen`: what it replaces in the entry.
  defp copy(w, by, number, id, seen) do
    copy = %{id: id, by: by, number: number, seen: seen, over?: false, sure?: true, typed?: false, closed?: false}
    Map.merge(copy, %{own: own(w, number), before: w.saved, moved?: false, same: [], perhaps: []})
  end

  # What a revision has otherwise than the entry. A block that the
  # entry of a translation has lost, or has got again since, is its own.
  defp own(w, number) do
    %{uids: uids} = revision = w.revisions[number]
    back = if w.c.kind == :translation, do: for(uid <- uids, uid not in w.saved_uids, do: {:text, name(uid)}), else: []
    w.saved |> diff(revision) |> Map.merge(Map.new(back, &{&1, value(revision, &1)}))
  end

  defp edited(w, who, part, value) do
    case w.shows[who] do
      :entry -> %{w | ops: w.ops |> Map.put(part, op(w, value)) |> Map.delete({:gone, elem(part, 1)})}
      copy -> update_in(w.copies[copy], &in_copy(&1, part, value))
    end
  end

  defp in_copy(copy, part, value),
    do: %{copy | own: Map.put(copy.own, part, value), same: List.delete(copy.same, part), typed?: true}

  defp typed(w, who, part, value) do
    of = w.shows[who]
    seen = if w.tabs[who].online?, do: value(document(w, of), part), else: w.offline[who].typed[part]
    typed = %{by: owner(who), of: of, part: part, n: w.n, on: held(w.tabs[who])}
    # In the entry what was kept from it is over then, too
    mine? = &(of == :entry and &1.of == of and &1.by == owner(who))
    # Offline, what is on the page can be of a copy that is saved since
    w = let_go(w, fn text, typed -> typed.part == part and (text == seen or mine?.(typed)) end)
    %{w | typed: Map.put(w.typed, value, typed), texts: Map.put(w.texts, value, typed)}
  end

  # The pending version that the page has
  defp held(tab) do
    id = tab |> EditorTab.document() |> Floki.attribute("input[name='translation_review[version_id]']", "value")
    with [id] <- id, {id, ""} <- Integer.parse(id), do: id, else: (_ -> nil)
  end

  defp let_go(w, text?), do: %{w | typed: Map.reject(w.typed, fn {value, typed} -> text?.(value, typed) end)}

  defp owner(:ann2), do: :ann
  defp owner(who), do: who

  defp stored_now(w, document) do
    ever = document.fields |> Map.values() |> Enum.concat(document.all) |> Enum.into(w.ever)
    uids = saved_uids(w.c)
    {gone, again} = gone_and_again(w, uids)

    copies =
      Map.new(w.copies, fn {of, copy} ->
        copy = %{
          copy
          | typed?: copy.typed? or (back?(w, copy, document) and not left_alone?(w, of)),
            # Though it is what it was by now
            moved?: copy.moved? or copy.before.order != document.order,
            perhaps: copy.perhaps ++ perhaps(w, of, document, gone) ++ beside(copy, again)
        }

        # A row that is taken out doesn't come back, as a block does. What was typed in it is
        # in the draft.
        cut? = fn {part, _} -> match?({:field, cell} when cell in @cells, part) and value(w.saved, part) != nil end
        own = again(w, copy.own, again) |> Map.reject(&(cut?.(&1) and is_nil(value(document, elem(&1, 0)))))
        follows = for {part, _text} <- back(w, own, document, gone), do: part
        {of, %{copy | own: own, same: copy.same ++ same(own, document) ++ follows}}
      end)

    {ops, away, unsure} = ops_left(w, document, uids)
    ops = Map.drop(ops, gone)
    w = %{w | saved: document, saved_uids: uids, ever: ever, unsure: unsure, copies: copies, ops: ops}
    %{w | away: Map.merge(w.away, away)} |> versioned() |> know_revisions()
  end

  # What is unsaved then, what was in blocks that are gone, and what can be there
  defp ops_left(w, document, uids) do
    # A block that somebody had deleted is, and would be there if it came again
    deleted = for {{:gone, _name} = part, op} <- w.ops, op.uid not in uids, do: part
    away? = fn name -> {:gone, name} in deleted or taken_away?(w, name, uids) end
    away = Map.filter(w.ops, fn {part, _op} -> match?({:text, _}, part) and away?.(elem(part, 1)) end)
    # Of two with one name the other is there
    twins = for {{:gone, name} = part, _op} <- w.ops, part not in deleted, name in twice(document.order), do: name
    ops = Map.drop(w.ops, deleted ++ Map.keys(away) ++ Enum.map(twins, &{:gone, &1}))
    unsure = for {name, text} <- Enum.zip(document.order, document.all), name in twins, do: {{:text, name}, text}
    {if(twins == [], do: ops, else: Map.put(ops, :order, op(w, nil))), away, unsure}
  end

  # With what somebody has in it. One that they put back is another block
  defp taken_away?(%{c: %{kind: :translation}}, _name, _uids), do: false
  defp taken_away?(w, name, uids), do: w.uids[name] in w.saved_uids and w.uids[name] not in uids

  # The blocks of its source that a translation has no more, and those it has got since. A
  # copy without one of these gets it when the entry does.
  defp gone_and_again(%{c: %{kind: :translation}} = w, uids) do
    gone = for uid <- w.saved_uids, uid not in uids, do: {:text, name(uid)}
    {gone, for(uid <- uids, uid not in w.saved_uids, do: {:gone, name(uid)})}
  end

  defp gone_and_again(_w, _uids), do: {[], []}

  # A copy that lacks the container has no place for what the source has added in it
  defp again(w, own, again) do
    box = for name <- w.saved.order || [], String.starts_with?(name, "in"), do: {:gone, name}
    lacks? = box != [] and Enum.all?(box, &is_map_key(own, &1))
    {in_box, others} = Enum.split_with(again, fn {:gone, name} -> lacks? and name in Process.get(:in_box) end)
    own |> Map.drop(others) |> Map.merge(Map.new(in_box, &{&1, true}))
  end

  # A translation has what its source has got by now. What somebody has in a block that is
  # neither stored nor the source's is in their draft. So it is when the source's block was
  # stored and isn't any more: it is there again as another.
  defp versioned(%{c: %{kind: :translation}} = w) do
    w = %{w | version: version(w.c)}
    now = w.version || w.saved
    translations_stay(w, now)
    %{w | ops: Map.reject(w.ops, fn {part, _op} -> part != :order and is_nil(value(now, part)) end)}
  end

  defp versioned(w), do: w

  # What somebody has typed and saved. Another text there is the source's own, put in as
  # if nobody had translated it.
  defp translations_stay(w, now) do
    source =
      for %{uid: uid} <- texts_in(EditSession.saved_rows(Article, w.c.source).blocks), do: hd(String.split(uid, "-"))

    texts = for name <- source, do: {:text, name}
    fields = for name <- ["title", "subtitle"] ++ @cells ++ @shots ++ @named ++ @quotes, do: {:field, name}

    for part <- texts ++ fields,
        text = value(w.saved, part),
        is_map_key(w.texts, text),
        value(now, part) not in [nil, text],
        do: problem("#{text} is no translation any more: #{inspect(now)}")
  end

  # A block it had something in, and that was taken out now, is back in it as its editor's work
  defp back?(w, copy, document) do
    not copy.closed? and Enum.any?(gone(w, document), &is_map_key(copy.own, &1))
  end

  # The copy's own stays where it is there when the entry gets that one again
  defp beside(%{own: own}, again),
    do: if(Enum.any?(again, fn {:gone, name} -> is_map_key(own, {:text, name}) end), do: [{:order, nil}], else: [])

  # What a copy can have or not, now that `document` is stored
  defp perhaps(w, of, document, others) do
    %{own: own, closed?: closed?} = w.copies[of]
    gone = gone(w, document)
    lost = for {:text, name} = part <- gone, left_alone?(w, of), is_map_key(own, part), do: {{:gone, name}, true}

    kept =
      for {:text, name} = part <- gone,
          closed?,
          not is_map_key(own, part),
          name in (own[:order] || []),
          do: {part, w.saved.texts[name]}

    # It is there again when the entry gets it back, and what was typed in it in a draft
    again = for {{:gone, name}, true} <- w.copies[of].perhaps, text = document.texts[name], do: {{:text, name}, text}

    lost ++
      kept ++ again ++ back(w, own, document, others) ++ if(own[:order] == document.order, do: [{:order, nil}], else: [])
  end

  # One that the copy hadn't is another block when somebody brings it back, and the entry's
  defp back(w, own, document, others) do
    for {{:gone, name}, _} <- own,
        text = document.texts[name],
        not is_map_key(w.saved.texts, name) or {:text, name} in others,
        do: {{:text, name}, text}
  end

  defp gone(w, document), do: for(name <- Map.keys(w.saved.texts) -- Map.keys(document.texts), do: {:text, name})

  defp left_alone?(w, of) do
    edits? = &(match?(%{online?: true}, &1) and edits?(&1, "#{w.c.form}_form"))
    not Enum.any?(w.shows, fn {who, shows} -> shows == of and edits?.(w.tabs[who]) end)
  end

  defp same(own, document),
    do: for({{kind, _} = part, value} <- own, kind != :gone, value(document, part) == value, do: part)

  # From the entry it leaves what is unsaved there. What was typed in a copy is discarded.
  defp activated(%{unsure: unsure} = w, :entry, revision) do
    {others, ops} = Enum.split_with(w.ops, &copied?(w, revision, &1))
    w = stored_now(%{w | ops: Map.new(ops)}, revision)
    %{w | ops: any_order(w.ops), unsure: for({part, op} <- others, do: {part, op.value}) ++ unsure ++ w.unsure}
  end

  defp activated(w, copy, revision), do: w |> let_go(fn _value, typed -> typed.of == copy end) |> written(copy, revision)

  # `document` is stored by a page that shows the entry, or a copy. That is over then,
  # wherever it is open.
  defp written(w, :entry, document) do
    w = stored_now(w, document)
    # What came while the save ran is as unsaved as before it
    %{w | ops: Map.filter(w.ops, fn {part, op} -> op.id == w.n and value(document, part) != op.value end)}
  end

  defp written(w, copy, document) do
    %{unsure: still} = w
    %{seen: seen, sure?: sure?} = w.copies[copy]
    {replaced, ops} = Enum.split_with(w.ops, fn {_part, op} -> op.id in seen end)
    {perhaps, ops} = Enum.split_with(ops, fn {part, op} -> {part, op.value} in seen end)
    gone = for {part, op} <- replaced ++ perhaps, do: {part, op.value}
    unsure = for {part, op} <- if(sure?, do: perhaps, else: replaced ++ perhaps), do: {part, op.value}
    w = let_go(w, fn value, typed -> typed.of == :entry and {typed.part, value} in gone end)
    shown = w.shows
    shows = Map.new(shown, fn {who, shows} -> {who, if(shows == copy, do: :entry, else: shows)} end)
    {others, ops} = Enum.split_with(ops, &copied?(w, document, &1))
    unsure = unsure ++ for {part, op} <- others, do: {part, op.value}
    ops = Map.new(ops)
    ops = if List.keymember?(unsure, :order, 0), do: Map.put(ops, :order, op(w, nil)), else: ops
    w = stored_now(%{w | ops: any_order(ops), shows: shows}, document)
    w = %{w | focus: Map.reject(w.focus, fn {who, _in} -> shown[who] == copy end)}
    over = fn {who, left} -> {who, if(shown[who] == copy, do: Map.put(left, :over?, true), else: left)} end
    w = %{w | offline: Map.new(w.offline, over)}
    put_in(%{w | unsure: List.keydelete(unsure, :order, 0) ++ still ++ w.unsure}.copies[copy].over?, true)
  end

  # A block of the source's that isn't stored yet, where the copy or the revision has its own
  defp copied?(%{c: %{kind: :translation}} = w, document, {{:text, _name} = part, _op}),
    do: is_nil(value(w.saved, part)) and value(document, part) != nil

  defp copied?(_w, _document, _op), do: false

  ## Looking

  # The page can have come to another document: the entry, or a copy of its editor's
  defp anew(w, who), do: put_in(w.shows[who], {:anew, w.shows[who]})

  # First at a page that has brought something
  defp looked_at(w) do
    who = Enum.sort_by([:bob, :ann, :ann2], &(not match?({:anew, _}, w.shows[&1])))
    Enum.reduce(who, w, fn who, w -> if w.tabs[who] && w.tabs[who].online?, do: look(w, who), else: w end)
  end

  # A page shows the document that its address names
  defp look(w, who) do
    moves? = match?({:anew, _was}, w.shows[who])
    was = if moves?, do: elem(w.shows[who], 1), else: w.shows[who]

    case find(w, who, was, moves?, System.monotonic_time(:millisecond) + 5_000) do
      {:ok, of, shown} ->
        named(w, who, of)
        w = if of == :entry, do: %{w | uids: by_name(w, who)}, else: w
        w |> put_in([:shows, who], of) |> lacks(of, shown) |> learnt(who, shown)

      {:error, of, shown} ->
        differs = if of, do: differs(w, who, was, of, shown)
        # What came while the page was waited for is in no draft otherwise
        EditSessionFlushes.flush_all()

        drafts =
          for {value, %{by: by}} <- w.typed, do: {value, if(kept(w, by) =~ value, do: :in_a_draft, else: :in_no_draft)}

        problem(
          "#{who}, who showed #{inspect(was)}, sees #{inspect(shown)}\n  at #{w.tabs[who].path}, " <>
            "which isn't #{inspect(of)}: #{inspect(differs)}\n  #{inspect(drafts)}"
        )
    end
  end

  # Of two with one name, the one that has what is unsaved
  defp by_name(w, who) do
    uids = uids(w, who)
    of_name = &(w.ops[{:text, name(&1)}][:value] == hd(texts_of(w, who, [&1])))
    uids = if uids |> Enum.map(&name/1) |> twice() == [], do: uids, else: Enum.sort_by(uids, of_name)
    Map.new(uids, &{name(&1), &1})
  end

  # The blocks a copy could be without, and is
  defp lacks(w, :entry, _shown), do: w

  defp lacks(w, copy, shown) do
    lacks = for {{:gone, name} = part, true} <- w.copies[copy].perhaps, value(shown, part), do: name
    put_in(w.copies[copy][:lacks], lacks)
  end

  defp addressed(w, who) do
    case address(w.tabs[who])["copy"] do
      nil ->
        :entry

      id ->
        Enum.find_value(w.copies, fn {of, copy} -> {copy.id, copy.by, copy.over?} == {id, owner(who), false} and of end)
    end
  end

  defp address(%{path: path}), do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  # What others have done takes a moment to reach a page
  defp find(w, who, was, moves?, until) do
    of = addressed(w, who)
    shown = w |> shown(who, own_uids(w, who)) |> Map.put(:twice, w |> uids(who) |> Enum.map(&name/1) |> twice())

    cond do
      of != nil and (moves? or of == was) and differs(w, who, was, of, shown) == [] ->
        {:ok, of, shown}

      System.monotonic_time(:millisecond) > until ->
        {:error, of, shown}

      true ->
        Process.sleep(25)
        w |> heard() |> find(who, was, moves?, until)
    end
  end

  # What a page shows otherwise than the document has it, `{part, shown, expected}`
  defp differs(w, who, was, of, shown) do
    expected = expected(w, who, was, of, shown)

    for({field, value} <- shown.fields, expected.fields[field] != value, do: {field, value, expected.fields[field]}) ++
      for(
        name <- Enum.uniq(Map.keys(shown.texts) ++ Map.keys(expected.texts)),
        shown.texts[name] != expected.texts[name],
        # Of two blocks with one name it can be the other's
        name not in shown.twice or
          expected.texts[name] not in texts_of(w, who, Enum.filter(uids(w, who), &(name(&1) == name))),
        do: {name, shown.texts[name], expected.texts[name]}
      ) ++
      if(expected.order == nil or in_order(expected) == in_order(shown),
        do: [],
        else: [{:order, shown.order, expected.order}]
      ) ++
      for name <- shown.twice -- (twice(w.saved.order) ++ w.back), of == :entry, do: {name, :twice}
  end

  defp texts_of(w, who, uids),
    do: for(uid <- uids, do: w |> shown(who, [uid]) |> Map.fetch!(:texts) |> Map.fetch!(name(uid)))

  # Two blocks with one text can't be told apart
  defp in_order(%{order: order, texts: texts}), do: Enum.map(order, &texts[&1])

  # The document, with what of the page can be there or not
  defp expected(w, who, was, of, shown) do
    expected = document(w, of)
    there = for {part, value} <- maybe(w, of) ++ (w.offered[who] || []), value(shown, part) == value, do: {part, value}
    expected = put_parts(expected, there)
    there = there ++ if(of == was, do: from_offline(w, who, of, expected, shown), else: [])
    expected = put_parts(expected, there)
    # A block of its own beside the saved one goes by the same name
    twice? = of != :entry and shown.twice != []
    if twice?, do: %{expected | order: nil}, else: expected
  end

  # What the entry has or hasn't, and a copy never has. A copy can have what is saved where
  # that was once what the copy has.

  defp maybe(w, :entry), do: w.unsure

  defp maybe(w, copy) do
    %{perhaps: perhaps, same: same} = w.copies[copy]
    Enum.reject(perhaps, &match?({:order, _}, &1)) ++ for(part <- same, do: {part, value(w.saved, part)})
  end

  defp from_offline(w, who, of, expected, shown) do
    %{typed: typed, was: was} = w.offline[who] || %{typed: %{}, was: nil}
    edits? = typed != %{} and edits?(w.tabs[who], "#{w.c.form}_form")

    # What was typed in a copy that another tab has saved is on offer in the entry
    over? = w.offline[who][:over?] == true

    for {part, value} <- typed,
        edits?,
        comes = if(over?, do: :perhaps, else: comes?(w, who, of, part, value(expected, part), was)),
        comes == :now or (comes == :perhaps and value(shown, part) == value),
        do: {part, value}
  end

  # Whether what was typed offline comes `:now`, where there is `now` in the document. A
  # colleague's text that is there since stays. What a save or an activation has put there
  # is nobody's by then, or somebody's, and who typed can be lost with a session.
  defp comes?(w, who, of, part, now, was) do
    crashed? = Enum.any?(Process.get(:steps), &match?({:crash, :entry}, &1))

    cond do
      # A copy that is its revision again can be without the block it was typed in
      is_nil(now) or taken_out?(w, part) -> :perhaps
      of != :entry or now == value(was, part) -> :now
      w.texts[now][:by] in [nil, owner(who)] or crashed? -> :perhaps
      true -> false
    end
  end

  # In a copy it can be back as another block
  defp taken_out?(w, {:text, name}), do: not is_map_key(w.saved.texts, name)
  defp taken_out?(_w, _field), do: false

  defp theirs?(_shown, nil), do: false
  defp theirs?(shown, {part, value}), do: value(shown, part) != value

  # What came of what the page has brought
  defp learnt(w, who, shown) do
    brought = Map.to_list((w.offline[who] || %{typed: %{}}).typed) ++ (w.offered[who] || [])
    # What a colleague has there instead is shown, in the input its editor is in too
    left? = is_map_key(w.offline, who) and theirs?(shown, w.focus[who])
    w = if left?, do: %{w | focus: Map.delete(w.focus, who)}, else: w
    w = %{w | offline: Map.delete(w.offline, who), offered: Map.delete(w.offered, who)}

    had = document(w, w.shows[who])

    for {part, value} <- brought, value(shown, part) == value and value(had, part) != value, reduce: w do
      w ->
        w = let_go(w, fn _value, typed -> {typed.of, typed.part} == {w.shows[who], part} end)
        w = put_in(w.typed[value], %{by: owner(who), of: w.shows[who], part: part})
        edited(w, who, part, value)
    end
  end

  # Above the form too. Nobody has anything in the place of what is typed in a copy.
  defp named(w, who, of) do
    tab = w.tabs[who]
    says = tab |> EditorTab.document() |> Floki.find(~s([data-testid="working-copy-notice"])) |> Floki.text()
    number = if of != :entry, do: w.copies[of].number
    says_so? = if number, do: says =~ "Revision #{number} ", else: says == ""

    asked? = tab |> EditorTab.document() |> Floki.find(@typed_over) != []

    (says_so? and address(tab)["revision"] == (number && to_string(number)) and not (asked? and of != :entry)) ||
      problem("#{who} shows #{inspect(of)}, and the page says #{inspect(says)} at #{tab.path}")
  end

  # Every text that is let go of by nobody is in a document that is shown, was stored, is
  # with the page that is offline, or in a draft
  defp accounted(w) do
    documents =
      for of <- Enum.uniq([:entry | Map.values(w.shows)]),
          do: w |> document(of) |> Map.update!(:texts, &Map.drop(&1, w.copies[of][:lacks] || []))

    there =
      for document <- documents,
          value <- Map.values(document.fields) ++ Map.values(document.texts),
          into: w.ever,
          do: value

    there = for {_, %{typed: typed}} <- w.offline, value <- Map.values(typed), into: there, do: value

    for {value, typed} <- w.typed,
        value not in there,
        not (kept(w, typed.by) =~ value),
        do: problem("#{value} is nowhere: #{inspect(typed)}")
  end

  # A text has gone from the work list where what is saved was typed on a page that had what
  # the source has there now. Nobody ticks any here.
  defp translated(w, listed) do
    gone = for {path, %{open?: false} = item} <- work_list(w.c), listed[path] != item, do: {path, item.digest}

    if gone != [] do
      {:ok, entry} = Translations.load_entry(Article, w.c.id)
      pending = Translations.editor_state(Article, w.c.id).pending

      [saved, now] =
        for entry <- [entry, (pending && Translations.pending_content(pending, entry)) || entry], do: texts(entry)

      for {path, digest} <- gone,
          text = is_map_key(now, path) && saved[path],
          on = w.texts[text][:on],
          digest_in(on, path) != digest,
          do: problem("#{path} isn't on the list any more, where #{inspect(text)} is saved, typed on #{inspect(on)}")
    end
  end

  defp texts(entry), do: for({path, :text, text} <- Sync.flatten_entry(entry, Article), into: %{}, do: {path, text})

  defp digest_in(version, path),
    do:
      version &&
        Repo.one(
          from(i in WorkItem, where: i.pending_version_id == ^version and i.path == ^path, select: i.source_digest)
        )

  # The last item there was for each text, and whether there is that still
  defp work_list(%{kind: :translation} = c) do
    member = Translations.get_member(Article, c.id)

    from(i in WorkItem,
      join: v in assoc(i, :pending_version),
      where: v.member_id == ^member.id and i.kind in [:translate, :review],
      order_by: i.id,
      select: {i.path, %{id: i.id, digest: i.source_digest, open?: is_nil(i.resolved_at) and v.status == :pending}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp work_list(_c), do: %{}

  defp kept(w, who) do
    from(d in RecoveryDraft, where: d.owner_id == ^w.c[who].id and d.status == :open, preload: :edits)
    |> Repo.all()
    |> Enum.flat_map(fn draft -> Enum.map(draft.edits, & &1.value) end)
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end

  # Everybody leaves, and opens the entry another day
  defp offered(w) do
    w = Enum.reduce([:ann, :ann2], w, fn who, w -> take(w, {who, :online}) || w end)
    w = Enum.reduce([:ann, :ann2, :bob], w, fn who, w -> if w.tabs[who], do: close(w, who, :noticed), else: w end)
    w = step(w, {:server, :notices}) || w
    out_of_time()

    for who <- [:ann, :bob], left = for({value, %{by: ^who}} <- w.typed, value not in w.ever, do: value), left != [] do
      w = w |> open(who) |> quiet()
      offer = offer(w.tabs[who])

      for value <- left,
          not (offer =~ words(value)),
          do: problem("#{value} is not on offer to #{who}: #{inspect(w.typed[value])}")

      close(w, who, :noticed)
      out_of_time()
    end
  end

  defp offer(%{view: view} = tab) do
    if has_element?(view, @offers) do
      EditorTab.push(tab, "draft_open", %{})
      copies = "#{@panel} button[phx-click=draft_review]"

      for id <- view |> render() |> Floki.parse_document!() |> Floki.find(copies) |> Floki.attribute("phx-value-id"),
          into: "" do
        view |> element("#{copies}[phx-value-id='#{id}']") |> render_click()
        view |> element(@panel) |> render()
      end
    else
      ""
    end
  end

  defp words(value), do: String.replace(value, ~r/<[^>]+>/, "")

  # With what the editors were told in this step
  defp problem(text), do: throw({:problem, text <> Enum.map_join(told(), &"\n  told: #{inspect(&1)}")})

  defp told do
    receive do
      %Phoenix.Socket.Broadcast{event: "toast", payload: toast} ->
        Process.put(:told, [Map.get(toast, :payload, toast) | Process.get(:told)])
        told()
    after
      0 -> Process.get(:told)
    end
  end

  ## Pages

  defp put_tab(w, who, tab), do: put_in(w.tabs[who], tab)

  # Bob's connection is never lost: his page needs no script
  defp open(w, who, path \\ nil) do
    tab = EditorTab.open(w.c.conns[who], who, w.c.form, path || w.c.path, script: who != :bob, in_turn: w.c[:in_turn?])
    remember(tab)
    w = %{w | focus: Map.delete(w.focus, who)}
    w |> put_tab(who, tab) |> put_in([:shows, who], if(who == :bob, do: :entry, else: {:anew, :entry}))
  end

  defp remember(tab), do: Process.put(:tabs, Enum.uniq([tab.view | Process.get(:tabs)]))

  defp close(w, who, server) do
    tab = w.tabs[who]
    EditorTab.close(tab, server)
    ghosts = if server == :unnoticed and tab.online?, do: [tab.view | w.ghosts], else: w.ghosts

    %{w | ghosts: ghosts, shows: Map.delete(w.shows, who), offline: Map.delete(w.offline, who)}
    |> put_tab(who, nil)
    |> left()
  end

  # The sessions that nobody is in any more end once they have stored what they have. What
  # was unsaved in the entry is in the drafts then.
  defp left(w) do
    EditSessionFlushes.flush_all()

    for {session, %{grace_ms: 0}} <- empty(), do: await_end(session)

    w = if EditSession.whereis(EditSession.ref(w.c.schema, w.c.id)), do: w, else: versioned(%{w | ops: %{}, unsure: []})
    %{w | copies: Map.new(w.copies, fn {of, copy} -> {of, reopened(w, copy)} end)}
  end

  defp reopened(w, copy) do
    name = EditSession.copy_name(w.c.id, w.c[copy.by].id, copy.id)
    open? = EditSession.whereis(EditSession.ref(w.c.schema, name)) != nil

    if copy.closed? and open? and not copy.typed?,
      do: %{copy | own: own(w, copy.number), before: w.saved, moved?: false, same: [], closed?: false},
      else: %{copy | closed?: not open?}
  end

  # Whether any session was waiting
  defp out_of_time do
    EditSessionFlushes.flush_all()

    for {session, %{stop_timer: {token, _timer}}} <- empty(), reduce: false do
      _ ->
        send(session, {:stop_if_idle, token})
        await_end(session)
        true
    end
  end

  # Those that nobody is in
  defp empty, do: for({_session, %{clients: clients}} = one when clients == %{} <- sessions(), do: one)

  # The sessions of this test, with their state
  defp sessions do
    for {_, session, _, _} <- DynamicSupervisor.which_children(EditSession.Supervisor),
        {:dictionary, dictionary} <- [Process.info(session, :dictionary)],
        self() in List.wrap(dictionary[:"$callers"]),
        %{} = state <- [state_of(session)],
        do: {session, state}
  end

  defp state_of(session) do
    :sys.get_state(session)
  catch
    :exit, _ended -> nil
  end

  defp await_end(session) do
    ref = Process.monitor(session)
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  # Until nobody has more to say. What the sessions have is stored by then, unless they
  # are to be slow about it.
  defp quiet(w, stored? \\ true) do
    if stored?, do: EditSessionFlushes.flush_all()
    {said?, w} = hear(w)
    for {_, %{online?: true} = tab} <- w.tabs, do: EditorTab.settle(tab)
    if said?, do: quiet(w, stored?), else: w
  end

  defp heard(w), do: w |> hear() |> elem(1)

  defp hear(w) do
    for {who, %{} = tab} <- w.tabs, reduce: {false, w} do
      {said?, w} ->
        {more?, tab} = EditorTab.hear(tab)
        remember(tab)
        Process.put(:told, tab.told ++ Process.get(:told))
        {said? or more?, put_tab(w, who, %{tab | told: []})}
    end
  end

  defp until(w, fun, until \\ System.monotonic_time(:millisecond) + 8_000) do
    w = heard(w)

    cond do
      fun.(w) -> w
      System.monotonic_time(:millisecond) > until -> problem("it never came to that")
      true -> Process.sleep(25) && until(w, fun, until)
    end
  end

  defp focus(%{view: view} = tab, form, path, in_entry, in_block) do
    if form == tab.form <> "_form" do
      [root | path] = path
      EditorTab.push(tab, in_entry, %{"field" => root <> Enum.map_join(path, &"[#{&1}]")})
    else
      [_form, uid] = String.split(form, "_form-")
      render_hook(view, in_block, %{"uid" => uid, "field" => Enum.join(path, "-"), "label" => "Text"})
    end
  end

  # What a part is called, the form its input is in and where
  defp input(w, who, cell) when cell in @cells do
    path = ["table_rows", to_string(Enum.find_index(@cells, &(&1 == cell))), "vars", "0", "value"]
    html = EditorTab.document(w.tabs[who])

    Enum.find_value(own_uids(w, who), fn uid ->
      form = "entry_block_form-#{uid}"
      path = ["entry_block", "block" | path]
      if html |> form_params("##{form}") |> get_in(path), do: {{:field, cell}, form, path}
    end)
  end

  defp input(w, who, shot) when shot in @shots do
    image = Enum.at(w.c.fixtures.images, Enum.find_index(@shots, &(&1 == shot)))
    path = ["entry_block", "block", "refs", "1", "data", "data", "gallery_object_overrides"]
    html = EditorTab.document(w.tabs[who])

    Enum.find_value(own_uids(w, who), fn uid ->
      form = "entry_block_form-#{uid}"
      titles = html |> form_params("##{form}") |> get_in(path)
      if titles, do: {{:field, shot}, form, path ++ [titles |> title_of(image) |> elem(0), "title"]}
    end)
  end

  defp input(w, who, name) when name in @named do
    path =
      if name == "note", do: ["identifier_metas", note_key(w.c), "note"], else: ~w(refs 2 data data values ingress_77)

    path = ["entry_block", "block" | path]
    html = EditorTab.document(w.tabs[who])

    Enum.find_value(own_uids(w, who), fn uid ->
      form = "entry_block_form-#{uid}"
      if html |> form_params("##{form}") |> get_in(path), do: {{:field, name}, form, path}
    end)
  end

  defp input(w, who, row) when row in @quotes do
    form = "#{w.c.form}_form"
    path = [w.c.singular, "quotes", to_string(Enum.find_index(@quotes, &(&1 == row))), "text"]
    {{:field, row}, form, w.tabs[who] |> EditorTab.document() |> form_params("##{form}") |> FormRows.input_path(path)}
  end

  defp input(w, _who, field) when is_binary(field), do: {{:field, field}, "#{w.c.form}_form", [w.c.singular, field]}

  # Of two with one name it isn't known whose text is in which
  defp input(w, who, n) do
    uids = own_uids(w, who)

    with uid when uid != nil <- Enum.at(uids, n - 1), false <- name(uid) in (uids |> Enum.map(&name/1) |> twice()) do
      if w.tabs[who] |> EditorTab.document() |> Floki.find("#child_block_form-#{uid}") == [],
        do: {{:text, name(uid)}, "entry_block_form-#{uid}", text_path()},
        else: {{:text, name(uid)}, "child_block_form-#{uid}", ["child_block" | Enum.drop(text_path(), 2)]}
    else
      _ -> nil
    end
  end

  # The title of a picture, and what its inputs are named by
  defp title_of(titles, image), do: Enum.find(titles, fn {_name, title} -> title["object_id"] == to_string(image) end)

  defp edits?(tab, form) do
    html = EditorTab.document(tab)
    Floki.find(html, "[data-closed] ##{form}") == [] and Floki.find(html, "##{tab.form}_form[data-closed]") == []
  end

  defp edited?(w) do
    Enum.any?(w.tabs, fn {who, tab} ->
      tab != nil and tab.online? and w.shows[who] == :entry and edits?(tab, "#{w.c.form}_form")
    end)
  end

  # What its editor has seen unsaved in the entry, there or before they opened a copy. And
  # what they can have seen there: it is known by its value alone.
  defp seen(w, :entry), do: for({_part, op} <- w.ops, do: op.id) ++ w.unsure
  defp seen(w, copy), do: w.copies[copy].seen

  defp revision(w, n) do
    numbers = w.revisions |> Map.keys() |> Enum.sort()
    number = Enum.at(numbers, rem(n - 1, length(numbers)))
    {number, w.revisions[number]}
  end

  # Gives the tab, with the page its editor ends up in
  # The page is asked for what it holds, and is sent on once it has answered
  defp to_revision(%{path: path} = tab, number) do
    drawer(tab, "select_revision", %{"revision" => number})

    Enum.reduce_while(1..200, tab, fn _time, tab ->
      if tab.path == path, do: {:cont, hear_soon(tab)}, else: {:halt, tab}
    end)
  end

  defp hear_soon(tab) do
    {said?, tab} = EditorTab.hear(tab)
    if not said?, do: Process.sleep(10)
    tab
  end

  defp drawer(tab, event, params), do: EditorTab.push(tab, event, params, "##{tab.form}-revisions-drawer-tab-activity")

  # The form without blocks writes at once, and the other when it has collected them
  defp save(%{c: c} = w, %{view: view}, meanwhile) do
    push_save(view, c.form, %{"stay" => true})
    w = answer(w, view, meanwhile, System.monotonic_time(:millisecond) + 10_000)
    settle(view)
    w
  end

  # The page is asked once more when its blocks are others by the time it has answered
  defp answer(w, %{proxy: {ref, _, _}} = view, meanwhile, until) do
    receive do
      {^ref, {:push_event, "b:submit", %{token: token}}} ->
        w = meanwhile.(w)
        push_save(view, w.c.form, %{"token" => token})
        answer(w, view, & &1, until)
    after
      10 ->
        if saves?(view) and System.monotonic_time(:millisecond) < until, do: answer(w, view, meanwhile, until), else: w
    end
  end

  defp saves?(view) do
    {components, _, _} = :sys.get_state(view.pid).components
    Enum.any?(components, fn {_cid, {module, _id, assigns, _, _}} -> module == Form and assigns[:processing] == true end)
  end

  defp send_blocks(w, message) do
    Phoenix.LiveView.send_update(w.tabs.bob.view.pid, BlockField, [{:id, "#{w.c.form}-blocks-blocks"} | message])
  end

  ## Sessions

  defp session_of(%{view: view}) do
    Enum.find_value(DynamicSupervisor.which_children(EditSession.Supervisor), fn {_, pid, _, _} ->
      is_pid(pid) and Process.alive?(pid) and is_map_key(:sys.get_state(pid).clients, view.pid) and pid
    end)
  end

  # It writes once a second, and has just written
  defp write_later(session) do
    :sys.replace_state(session, &put_in(&1.recovery.started_at, System.monotonic_time(:millisecond) + 60_000))
  end

  defp kill_session(session) do
    Process.exit(session, :kill)
    await_end(session)
  end
end
