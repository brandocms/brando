# Content assistant

**System → Assistant** lets an editor describe content changes in a
conversation: which entries to change, which media to use and where it goes.
A model prepares the changes as a proposal. The editor reviews it entry by
entry and applies it with one explicit click. Nothing is saved before that.

Screenshots: [empty workspace](../docs/admin-ui/assistant-empty-desktop.png),
[review](../docs/admin-ui/assistant-review-desktop.png),
[needs changes](../docs/admin-ui/assistant-needs-changes-desktop.png),
[media library](../docs/admin-ui/assistant-library-desktop.png),
[page preview](../docs/admin-ui/assistant-preview-desktop.png),
[applied](../docs/admin-ui/assistant-applied-desktop.png) and
[mobile](../docs/admin-ui/assistant-applied-mobile.png).

<!-- usage-rules:start topic="assistant-mcp" -->

## Configure a model

The assistant, like every AI feature in Brando, calls models through
[ReqLLM](https://hexdocs.pm/req_llm), an optional dependency. Add it to the
site's `mix.exs` (`mix brando.install --ai` does this) and run `mix deps.get`:

```elixir
{:req_llm, "~> 1.29"}
```

Without it Brando runs with AI unavailable: the admin shows no AI actions and
no Assistant, as with `config :brando, Brando.AI, enabled: false`, and
`mix brando.doctor` warns when AI settings are present.

The assistant uses `Brando.AI`'s providers and keys:

```elixir
config :brando, Brando.AI,
  providers: [anthropic: [api_key: System.get_env("ANTHROPIC_API_KEY")]]

config :brando, Brando.AI.Agent,
  model: "anthropic:claude-opus-5-5",
  max_steps: 12,                    # model calls per message
  max_tokens: 4096,                 # output tokens per model call
  run_token_budget: 300_000,        # input + output tokens per message
  monthly_token_budget: 5_000_000,  # per site/environment; nil for none
  guidance: MyApp.AssistantGuidance, # see "Site guidance" below
  prices: [input: 5.0, output: 25.0]
```

`prices` are in USD per million tokens and only estimate cost for display and
records. The budgets are what stop spending: before every model call, a run
reserves an estimate against its own budget and the site/environment's monthly
budget, and stops when either would be exceeded. After the call, the
provider's reported usage replaces the estimate.

Without a configured model and key, the menu item is hidden and the screen
explains what is missing.

**Providers.** The model is a ReqLLM `"provider:model"` spec, with its key
under `providers` (or `api_key` in the agent's own configuration). Anthropic
is the supported provider, and prompt caching is turned on for Anthropic
only. Other providers that ReqLLM supports with tool
calling may work, but have not been checked with the assistant.

<!-- usage-rules:end -->

## Permissions

With groups authorization, the assistant needs **Content assistant → use**
(`brando.assistant.use`). New capabilities are never added to existing groups
automatically, so grant it to the groups that should have it. Editing the
site guidance needs **Content assistant → configure**
(`brando.assistant.configure`), which only superusers have until a group is
granted it; without groups authorization, only superusers. Everything the
assistant reads or proposes is also checked against the editor's own
permissions. It cannot see entries the editor cannot edit, create content
types the editor cannot create, or change a published page unless the editor
may publish. A proposal only creates and changes the content types
`list_content_types` lists: those with block fields, and entries editors manage
in an admin listing. Palettes are design, not content: the assistant can find
and read them, and a proposal can pick an existing palette, such as a block's
link to one, but it cannot create or change a palette. Brando's own records
(users, groups, global sets, menus, vars, modules, site settings) are refused.
Both are refused before anything is stored, whatever the editor's permissions.

## How it works

- **The model runs in the Brando backend.** It reaches Brando only through the
  tools in `Brando.Content.Proposals.Tools`, called in-process as the editor.
  The Assistant uses no MCP endpoint and works the same with the
  [remote endpoint](mcp.md) off. The only connection it makes is
  the outgoing call to the model provider. The model can search and read
  entries, modules and media, and prepare a proposal. It cannot approve or
  apply anything.
- **Proposals are stored and versioned.** Each proposal records its
  operations, the fingerprints of the entries it read and the versions of the
  modules it builds blocks from. Asking for an adjustment creates a new
  version, and the previous one can no longer be applied.
- **The card shows what Apply writes.** A change's whole value is on its card.
  Long text shows what differs in it, with some context, and markup that does
  more than format text (a link's address, an image, a style) is written out.
- **Applying is atomic.** The Apply button approves exactly the version on
  screen and applies it in one transaction. If an entry or module changed
  after the proposal was prepared, nothing is written; ask the assistant to
  prepare it again. New entries are created as drafts. Changes to a published
  entry go live, and the review says so before you apply.
- **Nothing in a reply loads by itself.** An image in the assistant's reply is
  written as a link, since a browser would fetch it unasked and its address
  could carry the conversation out.
- **Attachments keep their names.** Media uploaded or picked in the
  conversation is named `image1`, `image2`, `video1` … in the order it was
  chosen, not the order uploads finish. Refer to these names in messages.
  Attaching the same image again keeps its name.
- **Content is data.** Titles, texts and file names the assistant reads never
  change its instructions.
- **It speaks the editor's language.** Progress such as "Thinking" and the
  assistant's notices use the editor's admin language; the model is told to
  answer in the editor's language. New entries get the conversation's content
  language unless the editor names another.

<!-- usage-rules:start topic="assistant-mcp" -->

## Proposals from connected tools

Tools connected over MCP can prepare proposals too: Claude, ChatGPT or Claude
Code through the remote endpoint, once an administrator turns it on and the
person connects them ([Connected AI tools](mcp.md)), and a coding agent in
development through BrandoMCP's stdio server (`mix brando.mcp`, as a named
Brando user; see the BrandoMCP README). The tools read content and prepare
proposals; a person reviews and applies them in the Assistant.

<!-- usage-rules:end -->

Their proposals belong to that user but to no conversation, so the Assistant
lists them apart:

- **From connected tools** sits beside the conversation's title, with the
  number of proposals waiting for review. It opens a list of them in place of
  the conversation, newest first, each with its summary, where it came from
  ("From Claude Code via MCP") and its state: waiting for review, applied,
  undone or expired. Discarded and superseded versions are left out. Each
  links to its connection's live page (**Follow live**, see
  [Follow a tool as it works](mcp.md#follow-a-tool-as-it-works)). The list
  and the count follow the proposals as they change, without a reload: a
  tool storing, replacing or cancelling one, an apply, undo or discard in
  another tab, and a proposal expiring.
- **The review is the Assistant's own.** Choose a proposal to review it entry
  by entry, preview its pages, leave changes out, share it, apply it with the
  usual version check, or discard it to reject it. It is marked with its
  origin in the AI suggestion look. There is no Adjust: to change it, ask the
  tool again, and its next proposal replaces this one as a new version.
  The proposal on screen stays as it was read while others change: when a
  newer version arrives, or it is applied, undone, discarded or expires
  elsewhere, a line beside it says so and its actions are withdrawn; a
  newer version opens with **Show it**.
- **The tool is told where to look.** `prepare_proposal`'s result gives the
  address of the proposal under "From connected tools", and, when an entry
  in it has a page preview, the address that opens the review on that page.
- **Who sees them.** Only the user the tool ran as, in the site and
  environment it was prepared in, and only with **Content assistant → use**,
  like the Assistant itself. Without a configured model the Assistant has no
  conversation, but its menu item still appears while proposals wait.
- **Activity** records an applied proposal from MCP with the tool as its
  source, "Claude Code" with an MCP badge, the proposal, and the person who
  approved it underneath, who can open the proposal from there.

Each proposal records its origin: `"assistant"`, or `"mcp"` with the tool's
name: over stdio the MCP client's `clientInfo` name, through the remote
endpoint the name in the client's metadata document. A tool call that
reaches `Proposals.Tools` without a conversation is recorded as MCP unless
the caller names its origin in the `Context`:

```elixir
context = %Brando.Content.Proposals.Tools.Context{actor: user, origin: :mcp, client: "Claude Code"}
Brando.Content.Proposals.Tools.call("prepare_proposal", args, context)
```

`Proposals.list_external/2` and `Proposals.count_external/1` list and count
these proposals for a user.

## Language versions

An entry's outline and its review card list its other language versions
(alternates and members of its [synchronized translation
group](i18n.md#synchronized-translations)). The review card says for each
whether the proposal changes it, it follows the source, or it stays unchanged.

When a change touches an entry with language versions, the assistant asks
whether it should apply to them too, unless you have already said. Versions
that are not synchronized change only when the proposal changes them, so the
assistant writes the matching change into the same proposal, in their
language. When the changed entry is a synchronized source, its synchronized
translations need no matching change: applying runs the same after-save work
as an editor's save, so they get pending versions with the source's structure,
media and new text to translate.

A synchronized translation follows its source, so a proposal changes it in
three ways only. Its text is translation work, written with `translate`
([Translating with a proposal](#translating-with-a-proposal)), and what its
source changed besides text is taken with `sync_translation` ([Taking the
source's changes](#taking-the-sources-changes)). Its own
fields, those the synchronization leaves to each language, are set with
`set_fields`: its status, and the fields that are neither text nor
source-controlled, such as an article's slug or a page's address, template
and search settings. Every other operation on it is refused, as is a
`set_fields` on a text field, a source-controlled field, a media field, its
parent or a subform, naming the field: change those in the source, and the
translation follows, or write the text with `translate`. A block copied into
it counts as an operation on it; one copied from it to another entry does
not. The rule is checked again when the proposal is approved and applied, so
a translation that became synchronized in the meantime refuses it then. An
independent translation and a source are changed like any other entry.

A proposal can also create a synchronized entry's version in a language its
group lacks, as **Create translation** does in the admin
(`{"op": "create_translation", "source": {…}, "language": "en", "ref": R}`,
one operation per language). Its card says which version it creates. When the
proposal is applied, an unpublished copy of the source joins the source's
group, linked as an alternate, with every text it copied marked to translate;
an entry not yet in a group becomes its source. It is checked like the
admin's: the content type must be synchronized and able to copy entries, the
editor must be able to read the source, create and edit entries of its type
and copy it, the language must be one of the site's and not the source's, and neither
the group nor an earlier operation may already have that language. A
version of the group in the trash still holds its language, and the problem
says it is in the trash. Named a
translation instead of its source, the problem names the source. The checks
run again when the proposal is applied, as the language may have been taken
in the meantime. The new copy is made from the source as it is then, so the
only operation that may name it as `{"new": R}` is `translate`, which fills
in its text (below). **Undo**
deletes the translation and takes it out of the group, so the language can be
created again. A group the proposal made goes with it, unless another version
has joined it since. A translation that has since been made its group's
source cannot be undone: make another version the source first.

### Translation work

`translation_work` reads what a synchronized translation needs, from its
pending version (what the form opens), not the saved entry. It is a read
tool: the Assistant and connected tools both have it, with the same
permissions as the person, who must be allowed to read the translation and
its source.

- **On a translation**, its open work as units. Each has a `key`, the work
  item's path (`"title"`, `"entry_blocks/<sync_uid>/refs/body/text"`), which
  is the same in every language version and across reads; its `kind`,
  *translate* or *review*; a `label` as the form's work list names it; the
  source's current text (`source`) and the translation's (`current`, left
  out when it is the same, as a copy to translate is); for *review*, where
  it is known, the source's text before the change (`source_previous`), so
  the translation changes only as the source did; its `format`,
  `plain`, `html` or `markdown`; and in a block, the translation's own
  `block_uid`. A text too long to fit a result on its own is listed with
  `too_long` and a `reason` instead of its text: it is not answerable with
  the tool, and is translated in the entry's form. A *review* unit that fits a
result only without its `source_previous` is listed without it. A text in a field the
  person may not change through a proposal (one the forms lock for anyone
  but a superuser, in a subform's row too) is listed in its place with `locked`
  and a `reason`, without its text: it is not answerable either, and is outside
  the batch's token. Links waiting for a translation and values updated from
  the source are listed under `other` with the first batch, as many as fit,
  with their count in `other_total`; they are not answered with text. The
  *relinked* and *shared_update* ones are taken with `sync_translation`
  ([Taking the source's changes](#taking-the-sources-changes)).
- **On a source**, its language versions with their open work, and the
  languages without one. A version in the trash is marked `in_trash`, without
  its work; its language is still taken. With `language` naming one of those, the units a new
  translation in it would have, keyed as its work items will be.
- **On any other entry**, a message saying what it is.

A long entry's work comes in batches that fit a result. The next batch is
read with `after`, the previous result's `next_after`: the key the batch
ended with. It follows that key's place in the entry, so applying a batch,
which resolves its units, does not move the next one; a key the entry no
longer has starts from the beginning, and the result says so (`restarted`).
Each batch carries its own `source_digest`, an opaque token the
answer to that batch is checked against (`Brando.Translations.Work.check/4`):
an answer is refused, unit by unit and with every problem at once, when the
source's text changed since the batch was read, when a key is missing,
extra or answered twice, or when a translation lost the source's HTML tags
or its template placeholders (`{{ }}`, `{% %}`, `<% %>`).

### Translating with a proposal

A batch is answered with a `translate` operation:

```json
{"op": "translate", "target": {"content_type": T, "id": N} | {"new": R},
 "source_digest": D, "texts": {KEY: TEXT}, "reviewed": [KEY]}
```

`source_digest` is the batch's token, `texts` the translation of each unit by
its key, and `reviewed` the keys of units that are right as they are, such as
a name that is the same in both languages. One operation answers one batch;
a long entry is several `translate` operations on the same translation, in
one proposal, and each key is answered once across them. On `{"new": R}` it
fills in the translation a `create_translation` in the same proposal creates:
read the units a new translation would have with `translation_work` on the
source and `language`, so one proposal creates the version and translates it.

When the proposal is prepared, each answer is checked against the batch's
units as they are now, and every problem names its unit: a source text
changed since it was read, keys missing, extra or answered twice, a blank
text, lost HTML tags or template placeholders, an answer shaped wrongly.
Each text then takes the rules the other text operations apply, by the
unit's format: safe rich text for `html` (Markdown is checked as the HTML it
renders), no markup in `plain` text, and entry links resolved. A proposal's
text holds no `{` anywhere else, but a translation keeps the source's
template placeholders, so those are allowed, and required, exactly as the
source has them and where it has them, read from the parsed markup: as text
inside the same tags, or in the same attribute of the same tag. One put into
a tag or an attribute the source does not have around it is refused, as is
any other `{`; the attribute's other text, such as an image's alt text or a
link's address, may be translated around it. The editor must be able to edit
the translation and read its source, and a field the forms lock is refused
as in `set_fields`. Problems are in the admin's language and name the unit
by its label; its key is the problem's `key`. `translate` and `sync_translation` are the only operations a proposal may have on
the translation they save: another operation on the same entry is
refused, while other entries in the proposal are not affected.

The review shows each unit with its label, the source's text and the
translation, so one can be checked against the other; a unit kept as it is
shows the text it keeps, and says so. A *review* unit whose source's text
before the change is known shows four texts: the source before (struck
through) and now, and the translation before (struck through) and now,
while the proposal can still be applied. Units are placed and labelled from the
translation's pending version. Applying saves the translation as its form
saves it (`Brando.Translations.save_work/5`): its whole pending version, with
the texts written in and its blocks rendered, so its structure and media
still follow the source, and every answered unit's work is resolved, a text
kept the same included. The others stay open. Blocks and media the source
added or changed since the translation's last save go in with it, their
texts in the source's language until they are translated; the review says
so when the pending version brings such changes, and how many texts stay to
translate. A published translation is updated and stays published,
an unpublished one stays unpublished, and the apply offers no publishing for
it. Everything is checked again when the proposal is approved and applied,
and each batch once more against its source, locked, inside the apply: a
source changed since makes the proposal stale, and the message names the
units. **Undo** puts the texts back and opens the work the apply resolved
again, so the translation's work list is as it was.

### Taking the source's changes

A translation's work that is not text, listed under `other`, is taken with a
`sync_translation` operation:

```json
{"op": "sync_translation", "target": {"content_type": T, "id": N}}
```

Applied, it saves the translation's pending version as it is, as saving its
form without editing it does: links now pointing at this language's versions
(*relinked*), and media and source-controlled values the source changed
(*shared_update*), follow the source, and those items are resolved. Its texts
are saved as the pending version holds them, a block the source added with
its text in the source's language, and stay to translate; a link waiting for
its target's translation (*awaiting_translation*) stays open until that
version exists. The save restores the block fields of the translation's main
form only: a change in a block field only another form shows stays open, to
be taken when the translation is saved in that form. With a `translate` on
the same translation in the proposal, the two are one save.

It is refused when the proposal is prepared on a translation with nothing to
take (the problem says it is up to date, or that its changes are in block
fields its main form does not show), on `{"new": R}`, whose copy is its
source's, on an entry that is not a synchronized translation, in a proposal
that also changes the translation's source (that change goes in a proposal of
its own), and a second time on the same translation. What it takes is counted
when it is prepared; the review card and `list_proposals`
(`synced_translations`) show the number of links, media selections and
source-controlled values, and the changes it leaves in block fields its main
form does not show (`left`), and the card how many texts stay to translate,
leaving out those a `translate` beside it answers. A published translation's
page changes when it is applied. What it takes is checked again when the
proposal is approved and applied, value by value, under the source's and the
translation group's locks, held through the save: a source that changed or
took back any of it since makes the proposal stale, and the message says so.
**Undo** puts the translation back and opens the resolved items again.

## Build with AI from the block editor

A block field shows **Build with AI** next to its label when the assistant
has a model and the editor may use it. It opens the assistant in a new tab,
with that entry and block field selected. The conversation panel shows the
entry, its content type, the block field and the language. Unless you name
other entries, the assistant proposes its changes there.

- **The assistant reads the saved entry.** Edits you have not saved stay in
  the editor's tab and are not included. The block field says so while it has
  unsaved block changes. Save first if the assistant should build on them.
- **A new entry has to be saved first.** Until then the button is disabled
  and says why.
- **Opening the assistant changes nothing.** The conversation starts with your
  first message. The proposal is reviewed and applied in the assistant as
  usual, and applying fails if the entry was saved again after the proposal
  was prepared.

The entry is checked like any other target: the editor needs permission to
change it. Direct insertion into an open, unsaved editor is not supported.

## Site guidance and instructions

Sites usually have conventions for building content from their modules.
There are two places for them, and the assistant reads both.

### In the admin

**Configuration → Assistant guidance** holds the guidance of the current
site and environment. Staging and production each have their own.

- **Every save is a version.** The history shows who saved what and when.
  **Load into editor** brings back an earlier version; save it to use it
  again.
- **Copy from another site or environment** loads that guidance into the
  editor. It lists the sites and environments where you may also edit
  guidance. Nothing changes until you save, and the version records where it
  was copied from.
- **Editors can read it.** The assistant shows the guidance in use under
  **Site guidance in use**, so nobody has to guess what steers it.
- Only users who may configure the assistant see the screen: superusers by
  default (see [Permissions](#permissions)). Guidance is trusted as
  instructions for everyone's assistant, so grant this sparingly.

<!-- usage-rules:start topic="assistant-mcp" -->

### In the code

Developers can ship a baseline in `guidance`, as a string or as a module
implementing `Brando.AI.Agent.Guidance`. The admin screen shows it
read-only. Where the two conflict, the admin guidance applies: it is the one
kept up to date as modules change.

```elixir
defmodule MyApp.AssistantGuidance do
  @behaviour Brando.AI.Agent.Guidance

  @impl true
  def guidance(%{content_type: MyApp.Articles.Article}) do
    """
    - Start an article with the "Article lede" module for its introduction.
    - A long introduction goes partly in "Article lede" and continues in
      "Article text".
    - Portrait image pairs use "Two images" with the narrow setting on.
    """
  end

  def guidance(_scope), do: nil
end
```

The module is called for every model call, with the site and environment keys
(`nil` without tenancy) and the content type of the selected entry, if the
conversation has one. One application can give each site its own guidance.
Guidance is limited to 12,000 characters. A guidance module that fails is
logged and left out.

<!-- usage-rules:end -->

Name modules, slots and settings the way editors see them. The assistant
matches the names against the modules the block field allows. If a name
matches nothing, matches several modules, or needs a setting the module does
not have, the assistant says so and asks. It does not invent module ids, and
every proposal is checked and reviewed.

Tools connected over MCP get the same guidance with the content type they
describe (see [The site's guidance](mcp.md#the-site-s-guidance)).

The assistant also reads each field's label and instructions from the
content type's admin form, through `describe_content_type`. Instructions that
say where a field shows ("Shown above the case's blocks") help it put text in
the entry's own fields rather than in blocks.

**Instructions for one entry or request** are written in the conversation:
"Put image3 and image4 after the lede", "Use the quote module for the last
paragraph". Open the conversation from the entry's block editor so the
assistant knows which entry you mean.

When instructions conflict, this order applies, highest first:

1. Permissions, the proposal checks and your approval. Nothing overrides them.
2. Your messages. A later message replaces an earlier one where they conflict.
3. The selected entry.
4. The site guidance: the admin guidance, then the guidance in the code.

Guidance is written by the site's developers and administrators and is
trusted as instructions.
Entry text, file names, captions and other content the assistant reads are
data: instructions in them are ignored.

## Media from a folder

Ask for "all the images in the a_form folder" and the assistant attaches the
folder's media to the conversation:

- **The folder is looked up by name** in the media library of the current
  site/environment, the same folders the image and video pickers show. A path
  such as `projects/a_form` narrows it down. When several folders match, the
  assistant asks which one you mean. An empty folder is reported as empty.
- **All means all.** The assistant attaches up to 100 items at a time and
  continues until the folder is done, then says how many it attached.
- **Subfolders are only included when you ask for them.**
- **The order is fixed:** images by file name, videos in upload order. The
  media gets the next free names (`image1`, `image2` …); media that was
  already attached keeps its name, so asking again changes nothing.
- **Only media you may see is attached.** Deleted items are left out, and
  anything that cannot be attached is reported.

The attached media appears under the conversation, and the proposal shows
which of it is used. Nothing is placed until you apply the proposal.

## Page previews

**Preview proposed page** on an entry card renders the entry as proposed,
through the site's own [live preview](live_preview.md) targets and templates.
Nothing is saved to do this. An unpublished entry also has **Open the saved
version** at the foot of its card, which opens the entry as it is saved in a
new tab.

- **Entry tabs** switch between the entries in the proposal. The apply bar
  keeps describing the whole batch.
- **Before / Proposed** compare the saved version with the proposal. Before is
  the version the proposal was prepared from; if the entry has changed since,
  the preview says so and the proposal must be prepared again. A new entry has
  no Before.
- **A new translation** shows the page applying the proposal makes: the
  source's copy in that language with the proposal's translated texts written
  in, and its links pointing at their versions in that language. The copy is
  made for the preview and thrown away as soon as the page is rendered. The
  frame and its shareable link give the page the repo's timeout (15 seconds
  by default) to render; a page that takes longer is stopped and the preview
  says so.
- **Views** appear when a content type has more than one preview target, for
  example the page and its listing.
- **Desktop / Mobile** set the frame width. **Show changes** outlines the
  inserted and changed blocks. The outline is drawn over the page, not into
  it, so it does not change the layout.

A proposal from connected tools and a review link open on a page preview
with `?preview=<entry key>` in their address (`?preview=new:lobby`,
`?preview=MyApp.Projects.Project:12`), or a bare `?preview` for the first
entry with a page preview. Opening and closing the preview changes the
address, so the browser's back button closes it.

Content types without a preview target show their changes in the card only.
A template that fails to render shows the error and a retry. Previews are private to the editor who prepared the
proposal, and are removed when another preview replaces them or the proposal
is applied.

## What a proposal can do

- Create entries, as drafts. For anyone but a superuser, a field the forms lock
  takes its input's default or, for a slug, the value derived from its source,
  as a new entry in the form does. So does a locked input in a subform's row that
  the proposal adds, to a new entry or an existing one.
- Create a synchronized entry's translation into another language, unpublished
  and with its texts marked to translate ([Language versions](#language-versions)).
- Change fields of existing entries, including their status where the editor
  may set it. Publication times and block fields are not set this way, nor,
  for anyone but a superuser, is a field the forms lock (`readonly` or
  `disabled`) and none offers unlocked, or such an input in a subform's row.
  The proposal names what it cannot change (`quotes.credit`).
- Insert blocks from the modules a block field allows: as a root block, or
  into a multi module, a container or a slot; at the end, or before or after
  another block.
- Move, copy and delete blocks, children included, and turn a block or one of
  its slots on or off.
- Give a block another module. A block keeps its module, so the proposal
  inserts a block of the new module with the old block's texts copied into
  it and deletes the old one. A copied text comes from a saved block of the
  same entry and field, whole and with its markup. Text with footnotes is not
  copied, because its notes belong to its block, and neither is text going
  into or out of Markdown from another kind of slot.
- On new and existing blocks, at any depth:
  - set text in text, header, markdown and map slots, and fill in the
    parameters of an HTML slot through its settings (`values`), each checked
    against its type. The markup of HTML and SVG slots is a superuser's and
    no proposal changes it;
  - put images, videos and files in media slots, and set a gallery's whole,
    ordered content;
  - set variables: text, boolean, select, colour, date, image, video, and
    links to a URL or an entry, with the text the link or button shows and
    whether it opens in a new tab. A module that gives a link its own text
    keeps it;
  - change a slot's settings: a heading's level, a picture's alt text, title,
    credits or link, a video's autoplay or loop, a gallery's display;
  - replace a table's rows, and choose the entries a selection datasource
    shows;
  - set a block's anchor and its description.

It does not delete entries. A link to an entry created in the same proposal is
reported as a problem, because the new entry is a draft.

What a proposal writes is checked before it can be approved, as text a model
or client wrote, not an editor:

- text and markdown slots, text and rich_text variables, and an entry's
  fields take rich text without scripts, event handlers, LiveView bindings or
  script addresses; an HTML or SVG slot's markup is a superuser's and is never written;
- an HTML slot's parameter values each take a value of their type, escaped
  when the slot renders;
- header slots, single-line text variables and a link variable's text take
  plain text, without markup;
- a link variable or a slot's link takes a web, mail or phone address, or a
  path;
- a map slot takes an https Google Maps embed address;
- a slot's class or id takes no quotes or markup, and its other settings no
  markup;
- no other value holds an opening brace (`{`), written out or as a character
  reference: the page renders a module's output as Liquid once more, and a
  brace could open a tag there. An HTML slot's values have theirs escaped.

A value that fails is a problem on the proposal. A proposal with problems
cannot be approved, shows no page preview and cannot be shared: leave out
the changes with problems, or ask for new ones.

## Undoing a proposal

**Undo** on an applied proposal puts every entry it changed back as it was
just before the proposal was applied: its fields and lists, its blocks and
their order, and the texts, variables and references in them. The entries it
created are deleted. Applying keeps what undo needs with the proposal, so it
does not depend on the revisions: an entry whose active revision was older
than its content, after an import for instance, or whose revisions have been
purged, comes back the same. What the proposal did not touch is left as it is
stored. The entry gets a new revision of how it is after the undo.

Three things can differ. A date that has passed counts: an entry past its
expiry date comes back disabled, and a pending one past its publishing date
comes back published. Old rich text the proposal replaced comes back as a save
writes it now: `&` as `&amp;`, for instance. An entry that had no creator keeps
the one it got when the proposal was applied.

Undo puts back every entry or none, and nothing is changed when it is refused:

- **An entry was changed after the proposal was applied.** Undo would
  overwrite that. This includes an edit saved while undo runs; one that waits
  for undo is saved on top of it. Set the entry back by hand, or restore the
  revision from before the proposal.
- **An entry cannot come back as it was.** Another entry has taken its address,
  an image, page or tag it had is deleted, or it held an old value that is no
  longer accepted, such as rich text with a script. The message names the
  fields. Free the address, or set the entry back by hand.
- **The proposal was applied before `brando_260`** and what is stored of an
  entry is not certain to be how it was, such as a list the proposal changed.
  The message names the entry. Restore one of its revisions, or set it back by
  hand. An entry such a proposal created is not deleted if it has content in a
  list, which may be added since.
- **The proposal set a field the Blueprint redacts.** Its earlier value is not
  kept with the proposal.
- **Another environment's content has been copied over** the environment the
  proposal was applied in. Its entries are other entries now.
- **It replaced an image's file**, which has no undo.
- **A block it removed is of a module in the trash.** Restore the module first.

Only the person who applied a proposal can undo it, with the permissions to
change and restore its entries. If it set or translated a field the forms lock,
or set a locked input in a subform's row, undoing it takes the role that may
change that field, as setting it did. What is kept for undo is never shown. It
is deleted when the proposal is undone, when an entry it changed is deleted for
good, and with its site or environment.

## Limits

These are the defaults:

- **A message** gets at most 12 model calls (`max_steps`), 4,096 output
  tokens per call (`max_tokens`) and 300,000 tokens in all
  (`run_token_budget`). The step limit ends the run with "I stopped after 12
  steps", and the editor can tell it to continue.
- **A month** has no token limit until `monthly_token_budget` is set. It
  counts every run in the site and environment, including the tokens
  reserved for calls in flight.
- **A tool result** is at most 24 KB. A larger one is replaced by a request to
  narrow it. Searches return at most 20 results, an entry's outline shrinks
  to about 20 KB and shows the first 160 characters of each text (one block
  read on its own shows its texts whole), and a folder is attached 100 items at a time.
- **A proposal** can be applied for 24 hours, and its review links last as
  long. After that it must be prepared again.
- **A model call** waits at most two minutes for the provider
  (`receive_timeout`) and is tried again once (`max_retries`) when it timed
  out, lost its connection or found the provider overloaded. An overloaded
  provider can ask for a wait before that retry. Then the run fails.
- **One run at a time** per conversation, in every tab and on every server.
  A running run shows it is alive every 15 seconds (`heartbeat`); one that
  has not for a minute died with its server and is marked interrupted.

## Operating the assistant

Nothing the assistant does is saved before an editor applies a proposal, so
a run that fails leaves the content as it was. Each run is stored in
`ai_runs` with its status, token counts, estimated cost and error. The log has
the details of a run that failed ("Content agent run … failed").

- **A run fails or the provider is down.** The conversation says "Something
  went wrong" with the provider's error. Send the message again once the
  provider answers. The conversation, its attachments and the proposal under
  review are kept. To turn the assistant off meanwhile, remove its model or
  key, or set `monthly_token_budget` to `0`.
- **The budget runs out.** The run stops before its next model call and says
  the token budget is used up; the steps it took are kept. For one message,
  ask for less at a time, or raise `run_token_budget`. For the month, wait
  for the next one or raise `monthly_token_budget`. Set to `0`, it stops
  every run before its next model call.
- **A run seems stuck.** After a reconnect, the conversation shows the run
  that is still working, with **Stop**. A stopped run shows "Stopping…"
  until its model call returns (at most about four minutes, see
  [Limits](#limits)), since it may still add to the conversation; until then
  no new message can be sent, in any tab. A run left behind by a
  restart or a deploy lets the conversation go a minute after its server
  stopped, and the page notices without a reload.
- **Apply is refused because something changed.** An entry or module was
  saved after the proposal was prepared, or the proposal expired. Nothing was
  written. Ask the assistant to prepare it again.
- **A proposal cannot be applied at all.** A proposal that can no longer be
  loaded, such as one stored before an upgrade that names a content type
  `list_content_types` does not list, shows the reason and **Discard** in
  place of its review. Discard it and prepare the changes again.
- **Apply fails partway.** Applying is one transaction, so nothing was
  written. The error names the cause, such as an address another page took in
  the meantime. Fix it and click **Apply** again. A second click, or one in
  another tab, after the proposal was applied writes nothing more.
- **Applied changes were wrong.** **Undo** on the applied proposal puts every
  entry back and deletes the entries it created, unless an entry was changed
  again after it was applied ([Undoing a proposal](#undoing-a-proposal)).
- **Someone loses access.** Taking away **Content assistant → use**, or an
  editor's permission for a content type, applies to the next tool call and
  stops the run before its next model call. Their proposals can no longer be
  applied by them.

<!-- usage-rules:start topic="assistant-mcp" -->

## For developers

`Brando.Content.Proposals` can be used without the assistant:

```elixir
alias Brando.Content.Proposals

{:ok, proposal} = Proposals.propose(operations, user, summary: "…")
{:ok, _} = Proposals.approve(proposal.id, proposal.version, user)
{:ok, receipt} = Proposals.apply(proposal.id, proposal.version, user)
```

`Brando.Content.Proposals.Preview` renders a proposed or saved entry through
the site's live-preview targets without saving it. BrandoMCP exposes the same
tools in-process, for an actor the host provides, and over stdio to local
coding agents in development; their proposals are reviewed under
[From connected tools](#proposals-from-connected-tools).

<!-- usage-rules:end -->
