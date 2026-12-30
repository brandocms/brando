# Block editor

Blocks are Brando's structured content system: editors compose entries from
**modules** (predefined templates with editable refs and vars), organized in
**containers**, reusable across **fragments**. This guide covers wiring blocks
into a schema, how the pieces fit, and how the editor manages state (useful
when debugging).

For exporting modules to editable Elixir DSL and importing changes back, see
[Module definitions as files](module_definitions.md).

## Terminology

"Module" here means a reusable block definition, not an Elixir module:

- **Module** (`Brando.Content.Module`, table `content_modules`) — the
  definition: template, refs and vars. Edited under Configuration → Modules.
- **Block** (`Brando.Content.Block`) — one instance in an entry. A block with
  `type: :module` renders the module named by its `module_id`.
- **Multi module** — a module with `multi: true` whose template renders child
  blocks. Each child is a block with `type: :module_entry`; these are distinct
  from blocks nested inside a container. An editor drags an entry to another
  block of the same multi module, an empty one too, on the canvas or in the
  block outline; a block of another module does not take it. A multi module
  with a media drop (below) makes an entry for each image or video dropped on
  its blocks.
- **Module set** (`Brando.Content.ModuleSet`) — a named subset of modules that
  a `blocks` form field offers via `module_set:`.

Names such as `datasource_module`, `parser_module` and `Brando.Type.Module`
refer to actual Elixir modules.

<!-- usage-rules:start -->

## Wiring blocks into a blueprint

Add `trait :blocks`, a `:blocks` relation and a `blocks` declaration in the
form:

```elixir
trait :blocks

relations do
  relation :blocks, :has_many, module: :blocks
end

forms do
  form do
    blocks :blocks
    # ... tabs/fieldsets for regular fields
  end
end
```

This generates the join schema (`MyApp.Pages.Page.Blocks`), the
`entry_blocks` association and a `rendered_blocks`/`rendered_blocks_at` pair
on the entry. Multiple block fields per schema are supported — each gets its
own relation, form declaration and rendered fields. Without `trait :blocks`
a `blocks` declaration fails to compile.

`blocks` goes directly under `form do`, never inside a `tab`, `fieldset` or
`inputs_for`, where it fails to compile. The block editor renders as its own
form after the entry form: nested in the entry form it would be a form inside
a form, and every change to an entry field would resend all its blocks.

Form options (passed via `blocks/2` opts):

- `module_set:` — restrict the module picker to a named set (default `"all"`).

## Rendering on the frontend

Blocks are rendered to HTML at save time and stored on the entry:

```heex
<Brando.HTML.render_blocks entry={@entry} />
<!-- or for a custom field name: -->
<Brando.HTML.render_blocks entry={@entry} field={:sections} />
```

`render_blocks/1` reads `entry.rendered_<field>` — no parsing at request
time. To parse at request time instead (e.g. for blocks containing
runtime-dynamic content), use `Brando.Villain.parse(entry.entry_blocks, entry)`
or the `render_data/1` component.

The HTML itself comes from your project's parser module, where each block
type's markup can be overridden — see the [Villain parser](villain_parser.md)
guide.

<!-- usage-rules:end -->

### Background renders

A change to a module, container, palette, fragment or global renders the
entries that use it again in the background, and so does processing an image
in a way that changes what its markup reads (see the media guide). A background render stores its
HTML only if the entry was not written while it rendered, and otherwise
renders again from what was saved, so it never stores over an editor's newer
blocks. A save that stores over a background render that read newer modules
queues another render of the entry.

Background renders run at a lower Oban priority than the render a save
queues for its own entry, so in the `default` queue an editor's save, uploads
and the other jobs there go ahead of them, however many are waiting. An entry
has at most one render waiting: a change that reaches it before that render
starts adds to it rather than queueing another, and saving the entry moves
it to the front.

An image refresh uses the saved associations. Changing the selection in an
open form does not make the entry a new owner until you save. Several image
changes to a saved entry share a render after five quiet seconds, with a
thirty-second limit from the first change. An upload can still refresh other
entries already using the image.

Code of your own that re-renders entries in bulk queues them in one insert
with `Brando.Content.RenderQueue.enqueue_map/2`. Work that reaches the same
entries step by step, outside the `default` queue, holds their renders so
each renders once: `enqueue_map(entries, hold: key)` at each step, then
`Brando.Content.RenderQueue.release(key)` at the end, or after each batch of
a long run. Held renders that are never released run 15 minutes after they
were queued. Only work that holds keeps a render waiting: a save, a cascade
or any other render queued without `hold:` for an entry whose render is held
makes that render run now.

### Render recovery

Brando keeps the stored HTML of **all** the entry's block fields if a module
is missing, a template fails or a background render unexpectedly empties a
populated block field. A preview can still show the diagnostic.
To empty a field intentionally, clear it in the editor and save the entry.
The listing’s **Re-render** action can also clear stale HTML after the
last block has been removed. Restoring or scheduling a revision with an
explicitly empty field clears it on publication. Content transfers and
recovery also respect fields that were explicitly emptied. A field can
empty when every active top-level block has an empty source, such as a
listing with no results or a synced Markdown document that was cleared.
For a container that passes through its children, this check includes each
active child.

Superusers can open **Utilities → Render recovery** in the affected
environment. Rejected renders appear first, with the entry schema and ID,
the field and any available block or line number. Correct the module or its
data, choose **Retry render**, then **Refresh list** to check the result.
A successful render clears the failure even if the output is unchanged.

For a change that rendered successfully but looks wrong, **Restore previous
HTML** puts back one previous set of populated HTML. A rejected render or
an unchanged result leaves that copy alone. Saving all block fields in
the editor or deleting the entry retires its copy. Restore checks that the entry
has not been edited since the replacement and refuses a stale copy. It
changes the displayed HTML immediately, consumes the copy and leaves the
blocks, fields and publication status as saved. When restoring a fragment,
Brando also queues its embedding entries. Fix the underlying cause before
the next render, which can replace the restored HTML again. Use
[revisions](revisions.md) to recover edited content.

<!-- usage-rules:start -->

## Modules, refs and vars

A **module** (`Brando.Content.Module`) can use either Liquex (`:liquid`) or
HEEx (`:heex`) templates. In Liquex:

- **refs** — named slots holding a block primitive (header, text, picture,
  file, video, gallery, map, …). Templates reference them as `{% ref refs.name %}`.
- **vars** — typed variables (`string`, `text`, `rich_text`, `color`,
  `select`, `boolean`, `image`, `file`, `video`, `gallery`, `link`, …)
  referenced bare by key: `style="color: {{ text_color }}"`. `rich_text` is
  sanitized rich text; `string` and `text` are plain.
- **multi modules** — a module whose template contains `{{ content }}`
  renders nested child blocks there (each an instance of a child module).

The equivalent HEEx forms are:

```heex
<article data-language={@language}>
  <h2>{@headline}</h2>
  <.ref block={@block} ref={:body} />
  <.content />
</article>
```

Vars are top-level assigns such as `@headline`. Renderer-owned assigns include
`@block`, `@refs`, `@entry`, `@identity`, `@configs`, `@links`, `@globals`,
`@navigation`, `@language`, `@locale`, `@request`, `@url`, `@entries`,
`@entries_with_meta`, `@content`, `@forloop` and `@render_context`. Var keys
that collide with these names are rejected.

<!-- usage-rules:end -->

Villain imports these HEEx components into module templates:

- `<.ref block={@block} ref={:name} />` renders an editable ref. Add `headless`
  and `:let={data}` to render the ref data yourself.
- `<.picture src={...} opts={[...]} />` and `<.video src={...} opts={[...]} />`
  render media.
- `<.entry_link var={@link_var} />` renders a link var; it also accepts a
  direct `href` or `entry` plus `field`. A link global is a link var too:
  `<.entry_link var={@globals["footer"]["email"]} />` renders its text and
  target. Printed as `{@globals["footer"]["email"]}`, interpolated or in an
  HTML attribute, a link var gives its URL, and so does `href` here; another
  component's attribute or a string function takes
  `Brando.Villain.Filters.link_url(@globals["footer"]["email"])`. A link global
  with no address, or one with a script or unknown scheme, is `nil`, so `:if`
  skips it. Other globals arrive as their values.
- `<.route ... />`, `<.route_i18n ... />`, `<.fragment ... />` and `<.t ... />`
  provide the corresponding Villain helpers.
- `<.content />` inserts rendered children in multi modules and containers.
- `<.editable_field entry={@entry} field={:title} />` and `<.editable …>`
  make an entry field editable in [frontend edit mode](frontend_edit.md#entry-fields);
  in Liquex, `{% editable_field entry.title %}` and
  `{% editable entry.cover %}…{% endeditable %}`.

HEEx uses normal Elixir expressions, comprehensions and conditionals in place
of Liquex filters and control-flow tags. Parent and child modules may use
different template types, which supports gradual migration.

> #### HEEx templates are trusted code {: .warning}
>
> HEEx module templates compile and execute as server-side Elixir; they are not
> sandboxed like Liquex. Only superusers create, change, import or delete
> modules and containers, in both authorization modes; no group can be
> granted it ([Authorization](authorization.md#scopes-and-defaults)).

**Containers** (`Brando.Content.Container`) wrap root blocks in a palette-
aware `<section>` wrapper (using `{{ content }}` in Liquex or `<.content />` in
HEEx).
**Fragments** embed another entry's blocks by reference.

Modules are managed in the admin under Configuration → Modules; entries
reference them by id, so template edits apply everywhere on next render.

A module that blocks use can't be moved to the trash while an entry outside
the trash holds one of them: `Brando.Content.delete_module/2` returns
`{:error, :module_in_use}`, and the admin's Delete names those entries
(`Brando.Content.list_entries_using_module/1`). Take the blocks out of them,
or move the entries to the trash, first. Nor does a module in the trash come
back into use: a save that adds a block of it, in an editor opened before the
delete, is refused with a message naming the module and the block, and
restoring an entry that holds one of its blocks (a page, with the fragments
trashed with it) is refused with a message naming the module to restore
first. Activating a revision that would bring back a block of it, and
duplicating an entry that holds one, are refused the same way, naming the
module and the block; a scheduled revision refused for it is not published,
and its schedule is dropped with a note in Activity. A content transfer's
import and recovery are refused as well ([Content
transfer](content_transfer.md#recovery)). Blocks an entry already
holds don't stop its saves, nor a revision that keeps them. The delete and
such a save or restore can't pass each other: whichever reaches the module
first finishes, and the other is refused. A site's
customization of a library module goes to the trash all the same, since its
blocks then render as the library module. That is not a **Reset to shared**:
the customization stays in the trash, and to customize the module again,
restore it from there. Restoring a module from the trash renders again the
entries that use it.

### Dropping media on a multi module

A multi module can take images and videos dropped on its blocks. In the module
editor, under Behavior, **Dropped media creates** names one of its child
modules and **Dropped media goes in** one of that child's `media`, `picture`
or `video` refs; in a definition file it is
`media_drop child: "<child uid>", ref: :<ref name>`
([Module definitions](module_definitions.md#children-and-table-templates)).

Its blocks then show a drop zone under their entries. Each file dropped
anywhere on the block, or chosen after clicking the zone, becomes one new
entry of that child module, in the order dropped, with the file in the ref. A
`media` ref takes an image as a picture and a video as a video, with the ref's
templates for them; a `picture` ref takes only images and a `video` ref only
videos. The files upload as a file dropped on the ref does, with the ref's
upload config. A file the upload would refuse, by its extension, type or
size, makes no entry and is listed to the editor, and so are the files of a
drop the block no longer takes (its setting changed since the page opened)
and those past the first 20 of one drop, the upload manager's batch. A file
dropped on an entry's own ref still fills only that ref.

An entry whose upload fails or is cancelled is removed again, wherever it has
been moved since, as long as it is still exactly as the drop made it. An entry
someone has changed in the meantime (typed in, or put a file in its ref) stays,
and the editor is told the upload failed. Only the upload of the dropped file
counts: another file dropped on the entry's ref meanwhile is that ref's own. A
video uploading straight to its provider (Mux, Bunny, Cloudflare, Vimeo) stops
when its entry is moved to another block, and that upload has failed.

The zone is not shown in a synchronized translation, whose blocks follow the
source, nor in the frontend editor while the block is an ancestor of the block
being edited.

The setting goes stale when its child module is deleted or moved, or the ref is
renamed or retyped in the child's editor. The block then shows no zone, the
definition export leaves the setting out, and the System check (`mix
brando.doctor`) names the module. The module editor shows the setting with what
is wrong so it can be chosen again or cleared, and saves of the module's other
fields still go through. Turning **Allow multiple entries** off clears it.

<!-- usage-rules:start -->

### Liquid tags and context

A Liquex template sees its vars by key, its refs as `refs`, and the render
context: `entry`, `language`, `identity` (`{{ identity.name }}`), `globals`
(`{{ globals.<set key>.<global key> }}`), `navigation`
(`navigation.<menu key>.<language>`), `configs`, and `links` (the identity's
links by lowercased name, `{{ links.instagram.url }}`). A module with a
datasource also gets `entries` (see [Datasources](datasources.md)).

Besides `{% ref %}` and `{% headless_ref %}`:

```liquid
{% picture entry.cover { sizes: 'auto', lazyload: true } %}
{% video entry.video { autoplay: true } %}
{% link cta %}
{% fragment partials footer en %}
{% route_i18n entry.language page_path show { entry.uri } %}
{% t en 'Read more' %}{% t no 'Les mer' %}
{% form contact %}
```

- `{% fragment %}` takes the fragment's parent key, key and language as bare
  words, not a quoted path. Like `<.fragment>`, it renders into the entry's
  stored HTML when the entry is rendered: nothing for a fragment that is
  unpublished then, and a change to the fragment's status shows in the entry
  on its next save. Outside development a missing fragment renders nothing
  and logs a warning.
- `{% t %}` outputs its string only when the entry's language matches.
  For reusable [module translations](module_definitions.md#translations-in-liquid-modules),
  use `{{ t.email }}` or `{{ t.greeting | interpolate: name: entry.title }}`.
  The entry's language selects the text, with the site default as fallback.
- `{% link %}` renders an `<a class="link">` from a link var.
- `{% route %}` and `{% route_i18n %}` call your router's path helpers;
  `page_path` is never localized.
- Filters are Brando's (`media_url`, `i18n`, `json_ld`, `date`, `markdown`,
  `src`, …) plus any `name(value, args…, context)` function you add to
  `MyAppWeb.Villain.Filters` (generated by `mix brando.install`), which wins
  over Brando's of the same name.
- A Liquex container template's `{{ content }}` is replaced literally: write
  it exactly so, with single spaces.

<!-- usage-rules:end -->

<!-- usage-rules:start topic="rendering" -->

`empty` matches a var with no value: `nil`, `""`, `[]` and `{}`. `blank`
matches those and `false`. So `{% if caption != empty %}` hides the markup
around an empty text var, and `{% when blank %}` matches any of those values.
A string of only spaces matches neither, and nor does a struct such as a link
var: test its `value`. In standard Liquid, `nil` is not `empty`.

`{% assign e = card.identifier | get_entry %}` loads the entry a link var
points to, for a card with its title, cover and other fields. An editor can
link to an entry of any status, but on the site `e` is only a published entry:
one that is a draft, pending, disabled or in the trash gives `nil`, so put the
card inside `{% if e %}`. Publishing the entry, by hand or at its `publish_at`,
renders the pages that link to it again, its own included, and the card
appears; unpublishing or deleting it takes the card away the same way. Live
preview and frontend edit mode give the entry whatever its status, so editors
see the card before launch; `{% if e.status == "draft" %}` marks one that is not
out yet. A card in an entry's own blocks
that loads the entry itself shows it as the form saves it, or in live preview
as the form has it.

<!-- usage-rules:end -->

<!-- usage-rules:start -->

### Writing templates safely

Only module, container, SVG and HTML ref templates run as Liquid. What editors
write is data: Liquid in a ref, a var, a global or a caption prints as text.

HEEx escapes what it prints; Liquid in a value it prints is text. Liquid prints
values as Brando gives them:

- Every var and global holding text arrives HTML-escaped, whatever its type
  (a link var's `.value` and `.link_text` too; by key, in `entries`, in table
  rows), as do `links` and the `link_url`/`link_text` filters; a comparison or
  `truncate` sees the escaped text. Markup belongs in a `rich_text` var.
- `rich_text` vars and globals arrive sanitized, to print between tags.
- `entry` and its preloads, `identity`, `configs`, `navigation`, `request`,
  `url`, ref data read through `refs` and a datasource's `entries` read the same
  way: `{{ entry.title }}` prints as text. A field the forms draw as
  `:rich_text` (see below) and a text ref's `text` arrive sanitized.
- `{{ entry.embed | raw }}` is a template's opt-in, for a plain field whose
  markup you trust.

So:

- In an attribute, write double quotes around the output.
- Never put rich text in an attribute as it is:
  `content="{{ intro | strip_html | escape_once }}"`.
- `url_decode` prints what it decodes as text: `%3C` prints `<`, escaped as
  a plain field is. Do not build an address with it: for a query string,
  `url_encode` the value.
- `escape` does not check an address's scheme, and neither does a link var's
  `.value`. Make a link from a link var with `{% link %}`, which drops a
  script address, or `link_url`.

```liquid
{%- comment -%} Don't {%- endcomment -%}
<figure title='{{ entry.title }}'>
<a href="/search?q={{ query | url_decode }}">{{ query }}</a>

{%- comment -%} Do {%- endcomment -%}
<figure title="{{ entry.title }}">
<a href="/search?q={{ query | url_encode }}">{{ query }}</a>
```

<!-- usage-rules:end -->

### What templates read

A character reference in entry text (`&shy;`) prints as the character it names.
In `<script>` and `<style>`, where character references stay literal, a brace in
a value a HEEx template prints shows as `&#123;`. Liquid in a HEEx template's
own code runs.

Tags (`{% picture %}`, `{% video %}`, `{% route %}`) read the record or the value
itself, and filters on a record (`media_url`, `absolute_url`, `date`, `i18n`) get
the record. A filter's text result goes back to being text; a filter of your own
that makes markup returns `{:safe, html}`. A record it returns reads like entry
data, also inside a list, and a filter given that record gets its credential
fields empty. A tag of your own reads its argument with
`Brando.Villain.TemplateView.eval/2`, and escapes what it prints.

The `date` filter takes a `strftime` format and a language:
`{{ entry.publish_at | date: "%a %-d. %b %Y", "no" }}` prints `tir. 1. des. 2026`.
`%A` and `%B` print the weekday and month in full (`tirsdag`, `desember`);
`%a` and `%b` shorten them, in English to three letters (`Tue`, `Dec`) and in
Norwegian to three letters and a full stop (`tir.`, `des.`), a name of three
letters or fewer written out (`mai`). A language Brando has no month and
weekday names for prints them in English. Without a language the filter uses
the current Gettext locale.

An option a tag prints as markup (`caption` on `{% picture %}` and
`{% video %}`, `title` and `play_button` on `{% video %}`) reads its value as
`{{ }}` does: a plain field's text is escaped, a rich-text field prints as
sanitized markup, and a literal the template writes prints as it is. To print
a plain field's markup there, make the field rich text, or pass a variable
assigned with `raw`. A `{% video %}` svg cover takes its `opacity`, `width`
and `height` as numbers only, and its size from the aspect ratio otherwise;
the `<video>` element gets `width` and `height` as written (`"100%"`).

Text that `assign` stores is escaped, as `{{ }}` prints it, and so is each
string a `for` or `tablerow` loop reads of a list of strings. The arguments that escape what
they print read such a variable as the text it stands for, so it is escaped
once, as the field passed directly is: `alt` on `{% picture %}`, the
arguments of `{% route %}` and `{% route_i18n %}`, `{% editable_field %}` and
`{% inspect %}`. An assigned list of strings reaches them as its strings. They
do so for the variable itself (`alt: q`), not for an expression on it
(`q.size` counts the stored text), and only when the assign or the loop's list
reads a field or variable, also in a filter (`{% assign alt = "Photo: " | append: entry.title %}`):
a value set from literals alone (`{% assign q = "A&amp;B" %}`), or from a
name holding one, was never escaped, and reaches them as it is. `{% assign alt = entry.title %}{% picture entry.cover { alt: alt } %}`
and `{% for tag in entry.tags %}{% picture entry.cover { alt: tag } %}{% endfor %}`
print the text escaped once, and `{% route %}` builds its address from the
text as typed. Every other tag and option gets the assigned text escaped. A
tag of your own that escapes what it prints can read an argument the same way
with `Brando.Villain.TemplateView.eval_typed/2`. A variable set with `capture`
holds the HTML it printed, which a tag escapes again.

A plain map a filter of your own builds reads like what the filter was given.
Built from `entry` or a datasource's `entries`, it reads like entry data. Built
from what the parser has already escaped, such as `block`, `globals` or the
`vars` of a multi module's entries, it reads as that data does: its strings
print as they are, markup and all, and its credential fields show. Such a
filter wraps what it returns with `Brando.Villain.TemplateView.wrap/2`, so it
reads like entry data:

```elixir
defmodule MyAppWeb.Villain.Filters do
  use Brando.Villain.Filters
  alias Brando.Villain.TemplateView

  # {% assign cases = block | related_cases %}
  # {% for case in cases %}<a href="{{ case.url }}">{{ case.title }}</a>{% endfor %}
  def related_cases(block, _context) do
    block.uid
    |> MyApp.Cases.list_related()
    |> Enum.map(&%{"title" => &1.title, "url" => &1.url})
    |> TemplateView.wrap()
  end
end
```

In a multi module, pass a filter an entry's `vars` (`e.vars | my_filter`), not
the entry. Given the entry, the filter gets `vars` as a view: `vars["title"]`
fails inside it and Liquid treats the filter as unknown, so it prints nothing.

`escape` never encodes twice; `url_encode`, `slugify` and `markdown` read escaped
text as the text it stands for. `markdown` gives rich text its markup,
sanitized as when it was read, rather than reading it as Markdown. `size` and
`truncate` count a brace as one character, and `size` gives 0 for a record and
the number of pairs for a map. `replace` and `remove` find a placeholder such
as `{{name}}` in what an earlier filter gave. `map` reads each field as `{{ item.field }}` does,
so a rich-text field gives its markup.

A value printed right after a `{` the template printed, as in
`{{ "{" }}{{ entry.title }}`, starts no Liquid: a `{` or `%` it starts with
prints as a character reference, also with a tag between them that prints
nothing. With text between them, as in `{{ "{" }}"a": {{ json | raw }}}`, the
value prints as it is.

A field the application keeps as an atom, such as an entry's `status` and
`language` or an `Ecto.Enum` attribute, reads as its text, also in a list:
compare it with a string (`{% if entry.status == "published" %}`,
`{% if image.formats contains "webp" %}`, `entries | where: "status", "draft"`),
and it prints as the atom's name. `nil`, `true` and `false` stay as they are.
A filter of your own given such a field (`{{ entry.status | my_filter }}`) gets
its text, and so does a tag given a variable assigned from it; given the record,
or the field itself (`{% my_tag entry.status %}`), they get the atom.

A field at the top of a form prints as rich text when the default form draws
it as a `:rich_text` input, or when only named forms draw it, each as a
`:rich_text` input. When forms disagree, the default form decides: a field it
draws as a textarea prints as text, so what was typed there stays text even
if another form draws the field as rich text. A field in a subform's rows
follows the same rule, read from the forms' subforms on that relation: the
default form's subform decides when forms disagree, and a row field it does
not draw then prints as text. A row that is a record of a schema with forms of
its own (a `has_many` or `has_one` relation) also prints a field as rich text
when that schema's own forms draw it so, by the rule for top-level fields.
What a save checks is set by the form it comes
from and the default form (see [Rich text](blueprint_forms.md#rich-text)).

Liquid in a value printed with `raw` stays text. `raw` reads escaped text as
what it stands for. Rich text needs no `raw`: a rich-text field, a subform
row's, a text ref's `text`, a picture's rich-text caption, and a
`rich_text` var or global arrive sanitized, and `raw` prints them as they print
without it, so what an editor typed in them (`<img …>`) stays text. That holds
after a filter (`{{ entry.body | truncate: 100 | raw }}`), for each piece of a
`split`, and through `assign`. Text a filter joins from rich text and other
text (`append`) is left whole by `raw`. A `capture` is new text, which `raw`
decodes: do not print a capture that holds rich text with `raw`. A comparison
sees escaped text: `{% if entry.title == "R&D" %}` compares with `R&amp;D`.

A field of rendered blocks (`rendered_blocks`, and `rendered_<name>` for each
other block field) reads as escaped text, and
`{{ entry.rendered_blocks | raw }}` prints the HTML as it is stored, so what an
editor typed in a block stays text. Text a filter makes from it, or a piece of
a `split`, `raw` leaves escaped. `url_decode` on rich text sanitizes what it
decoded again, as rich text is sanitized when read, and it prints as markup.
On other text, what it decoded is escaped as a plain field is when read:
`{{ entry.title | url_decode }}` prints `%3Cb%3E` as the text `<b>`, a filter
after it or a comparison sees `&lt;b&gt;`, and `raw` after it prints the
markup, as it does for a plain field. To cut a decoded query string apart,
split on the escaped character: `split: "&amp;"`, not `split: "&"`.
`url_decode` leaves a `%` as typed when two hex digits do not follow it, or
when its escape does not decode to a whole UTF-8 character (`5%be off`).

A picture's or image's title that holds the caption editor's markup prints only
the elements that editor makes (paragraphs, headings, lists, line breaks,
emphasis, links, spans, subscript and superscript) with the attributes it gives
them: a link's address, target, `rel`, class and identifier, a paragraph's or
heading's class and alignment, a span's class, colour and anchor id, the number
an ordered list starts at. Any other
element is left out and its text kept. A title without that markup is text.

A user shows only `id`, `name`, `email`, `language`, `role`, `avatar`, `active`,
`job_title`, `same_as` and its timestamps. No field with a credential word in its
name (`password`, `secret`, `token`, `api_key` and the like) reaches a template,
through `{% inspect %}` either.

## HTML refs

An HTML ref holds markup a superuser writes: an embed, a widget's mount
point. Editors fill in its **parameters**, the way a parameterized SQL query
takes values, and never see or change the markup.

A superuser writes the template and declares each parameter with a key, a
label and a type. The template names a parameter as `{{ key }}`:

```html
<div class="checkin" data-checkin="{{ checkin_id }}"></div>
<script src="https://widgets.example.com/checkin.js" data-id="{{ checkin_id }}"></script>
```

Editors see one input per parameter, labelled with its label. On render,
each value is checked against its type and escaped for it; a value that is
not valid renders as nothing, and the editor refuses to save it.

| Type | Takes | Safe in |
| --- | --- | --- |
| `id` | Letters, digits, `_` and `-` | Anywhere, a script included |
| `number` | An integer or a decimal number, such as `42` or `-4.5` | Anywhere |
| `url` | An `https:` address or a relative one, escaped for an attribute | A quoted attribute |
| `text` | Any text, HTML-escaped | Element content and quoted attributes |

`{`, `}` and `%` in a value are escaped too, and a placeholder inside the
template's own Liquid (`{% {{ key }} %}`) takes no value, so a value never
forms Liquid. Only
`{{ key }}` of a declared parameter is replaced, with optional spaces and no
filters; any other `{{ … }}` in the template is left for the page's Liquid
pass, as before. A template without parameters renders as it is.

The template belongs to the block. The module's HTML ref is the template
new blocks start with, and saving a module leaves the template, parameters
and values of existing blocks as they are. A superuser changes one block's
template in the block editor.

Only a superuser (`Brando.Authorization.Boundary.superuser?/1`) changes an
HTML ref's template and parameters, or an SVG ref's code, also in a media
slot. The server holds every save to that (`Brando.Content.RefGuard`):
markup another user sends is put back, and their other changes are kept. It
also keeps each ref's type to what its module defines, for everyone, and only
a superuser moves a saved block to another module, which holds the block's
refs and vars to the new definition. A copy
of a saved block keeps its markup, as long as a saved block of the same
module holds that markup. The same holds when a non-superuser restores a
revision, or saves while a superuser has unsaved markup changes in the
same entry: the saved markup stays, and a superuser makes the change. AI
translation translates the values of `text`
parameters, and a content assistant proposal fills in values through a
slot's settings.

A project parser that overrides `html/2` gets the template, parameters and
values in its data; call `Brando.Villain.Blocks.HtmlBlock.render/1` to fill
them in.

## What a var's definition holds

A var's type, key and options belong to its definition: the module, the
table template for a table row's var, or the global set. A block save holds
them there (`Brando.Content.VarGuard`), for everyone: a saved var keeps its
own, a new var takes its definition's, and a new var whose key has no
definition is left out, so a copy of a block leaves behind a var its module no
longer defines; restoring a revision brings it back. Saving a module and resolving stale blocks change them on the
server.

A value is checked for its type: a colour, a date, a datetime, or one of a
`select` var's options. A value stored before these checks stays until it
changes, and a copy of a block leaves it empty.

The Globals screen fills in values only. Setting up global sets
(`/admin/config/global_sets`) takes a superuser in legacy mode. In groups
mode filling in values takes the Edit values permission on global sets, and
setting them up takes Edit, which includes it (see
[Groups and authorization](authorization.md)).

When another editor saves a global set, fields you have left alone update
automatically. If you both changed a field to different values, Globals
keeps your edit in the field and shows both values. Choose **Keep mine** or
**Use saved value** for each conflict, then **Save** the set. A link counts
as one field, including its text and destination. If the saved value changes
again before you save, you get to compare it again. Saving one set leaves
your edits in the other tabs in place.

## Named block regions

A **Blocks** ref (`:blocks` in [module definitions](module_definitions.md))
gives an ordinary module a named insertion point for its own collection of
module blocks, such as a sidebar. See
[Footnotes and block regions](footnotes.md#block-regions).

## Footnotes

Footnotes are notes attached to a text ref or a Blueprint rich-text field, each
a small collection of ordinary modules. They are off by default. See
[Footnotes and block regions](footnotes.md#footnotes) for configuration and
rendering.

## Live preview

With a `preview_target` configured for the schema (see the Live Preview
guide), the editor renders block changes into the preview iframe as you
type — block-level diffs are morphed in place; structural changes and media
swaps reload the preview.

## How the editor manages state (debugging notes)

The admin editor follows a **single-owner** architecture (see also the
brando-blocks skill, `.claude/skills/brando-blocks/SKILL.md`, if you're working
on Brando itself):

- Each block is a live_component that owns its editing state exclusively.
  Parent re-renders never overwrite a mounted block's form.
- The `BlockField` component owns order, nesting and a uid-keyed **param-diff
  store** (`BrandoAdmin.Components.Form.BlockField.Ops` — a pure reducer).
  Blocks emit small named ops at every commit point; forms never travel
  between components.
- What an editor does with a block (insert, duplicate, copy, paste, move in the
  outline, delete, collapse) goes to `BlockField` by uid. It reads the block
  and its place from the store, changes the store, and then tells the blocks on
  the page what to show.
- An entry opens with its first 20 blocks, the ones inside other blocks
  counted. The rest are placeholders with their name and description until the
  editor scrolls near them, goes to one or presses ⌘F (Ctrl+F). The store has
  every block from the start, so a save, the preview and other editors' changes
  don't depend on which are on the page.
- Save, live preview and share all **materialize** entry changesets from the
  diff store in one pass. Sequence always derives from list order; untouched
  blocks produce empty updates (no SQL).
- After a save, mounted blocks are re-seeded with freshly persisted data
  (`replace_form` cascade) so continued editing diffs against real db ids.
- Multi-user editing ships op snapshots over PubSub; a receiving editor's
  save cannot clobber another editor's shipped changes.
- An entry's edit session stores each editor's unsaved blocks about a second
  after a change ([Draft recovery](revisions.md#draft-recovery)). A page that
  reconnects gets them back from there, and sends what it had typed since.

Practical implications:

- If a block's content "looks saved" but is missing after reload, check the
  op store path: the handler that changed the form must go through
  `Block.assign_block_form/2` (or `Block.commit_ref_data/2` for media
  commits). A form assigned directly never reaches the store.
- JavaScript that sets up something in a block has to do it when the block is
  drawn, which can be long after the page loads. Listen for
  `brando:block-mounted` on `document`; its `detail.uid` is the block's uid.
- `BlockField rejected block op` log errors mean the op state and the UI
  state disagree — report them; they are never expected in normal operation.
