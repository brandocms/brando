import TipTap from '../../components/TipTap/TipTap.svelte'
import { mount, unmount } from 'svelte'
import { createDocument } from '@tiptap/core'
import { EditorState, Selection } from '@tiptap/pm/state'
import { readFootnoteLabels, renumberFootnotes } from '../../components/TipTap/extensions/Footnote'
import { captureRange, mapRange } from '../../components/TipTap/selection'
import { carryOver } from '../../components/TipTap/carryOver'
import { linkClass } from '../../components/TipTap/extensions/Link'
import { normalizeUrl } from '../../components/TipTap/urlPolicy'
import { resolveCapabilities } from '../../components/TipTap/config'
import { defaultLabels } from '../../components/TipTap/labels'
import { write } from '../../Presence/drawn'
import pending from '../../Presence/pending'
import { inUse } from '../../Presence/theirs'
import { unheard } from '../../Presence/unstored'
import RichTextPreview from './preview'
import visitBlock from '../Form/visitBlock'
import { ONE_INPUT } from '../Form/oneInput'

const readJSON = (value, fallback = {}) => { try { return value ? JSON.parse(value) : fallback } catch { return fallback } }

export default app => ({
  mounted() {
    this._handlers = []
    this._noteRanges = new Map()
    this._revision = -1
    this._destroyed = false
    this._input = this.el.querySelector('.tiptap-text')
    this._field = this.el.dataset.tiptapType === 'rich_text' ? this._input.name : this.el.closest('.blocks-wrapper')?.dataset.blockField
    this._shown = this._input.value
    this._sessionRoot = this.el.closest('.brando-form')
    this._sessionChanged = () => {
      // An editor waiting for its bind has no Svelte instance yet. Its
      // previous session released the input just like a mounted editor's.
      if (!this._held && (this._instance || (this._session && this._sessionRoot.brandoSession))) this.restartEditor()
    }
    this._sessionRoot?.addEventListener('brando:text-session', this._sessionChanged)
    // Only block-owned fields defer editing. Ordinary Blueprint inputs keep
    // their toolbar and editor available as soon as the form opens.
    if (this.el.dataset.tiptapType === 'block' || this.el.closest('.blocks-wrapper, .block-slot-drawer')) {
      this._preview = new RichTextPreview(this.el.querySelector('.tiptap-target'), event => this.activate(event), (uid, number) => this.openFootnote(uid, number))
      this.renderPreview()
      this.updateFootnoteNumbers()
    } else {
      this.mount()
    }
    this.setupHandlers()
    this.updateEditable()
    app.components.push(this)
  },

  renderPreview() {
    if (!this._preview) return
    this._preview.update(this._input.value || '', { ...defaultLabels, ...readJSON(this.el.dataset.tiptapLabels) }, this.accessibility())
  },

  updateFootnoteNumbers() {
    // Removing the last marker also changes numbering in neighboring fields.
    const footnotes = !!this.el.querySelector('.tiptap-footnote')
    if (footnotes || this._hadFootnotes) renumberFootnotes(this.el)
    this._hadFootnotes = footnotes
  },

  locked() {
    return this._unsupported || !!this.el.closest('[data-presence-locked="true"], .field-locked') || this.el.dataset.tiptapReadonly === 'true'
  },

  // `signal` belongs to the visit that asks (`Form/visitBlock.js`): given up
  // before the editor is there, it no longer wants the focus.
  activate(event, action, signal) {
    if (this._destroyed || this.locked()) { this.activated(); return }
    if (this._editor) {
      if (signal) this.focusNow()
      else this._editor.commands.focus()
      action?.()
      this.activated()
      return
    }
    this._activateSignal = signal
    if (this._activating) return
    this._activating = true
    this._activateAction = action
    this._activatePoint = event && { left: event.clientX, offset: event.clientY - this._preview.content.getBoundingClientRect().top }
    // An editor that is on its way already takes the focus when it is there
    if (!this._preview) return
    this._preview.destroy()
    this._preview = null
    this.mount()
  },

  // The text has the focus, or will not get it: a visit waits no longer.
  activated() {
    this.el.dispatchEvent(new Event('brando:tiptap:activated'))
  },

  // For a visit, which has scrolled. The editor's own focus command scrolls
  // too, and waits another frame, in which the editor can have gone elsewhere.
  focusNow(selection) {
    const { view, state } = this._editor
    if (selection) view.dispatch(state.tr.setSelection(selection))
    view.focus()
  },

  // "Add note" on selected text: the panel opens a composer for it, and once
  // the note exists (`b:tiptap:note:<id>`) the text gets its mark.
  addNote(from, to, text) {
    if (!this._editor || this.locked()) return
    const token = crypto.randomUUID()
    this._noteRanges.set(token, captureRange(this._editor, { from, to }))
    app.notes?.composeText(this.el, { quote: text.slice(0, 500), tiptap_id: this.el.id, token })
  },

  openFootnote(uid, number) {
    if (this.locked()) return
    if (!uid) this._footnoteRange = captureRange(this._editor, { from: this._editor.state.selection.to, to: this._editor.state.selection.to })
    this.pushEditorEvent(uid ? 'open_footnote' : 'create_footnote', { uid, number, ref_name: this.el.dataset.footnoteRef, field: this.el.dataset.footnoteField, tiptap_id: this.el.id })
  },

  mount() {
    if (this._sessionRoot?.dataset.textSession && !this.locked()) {
      // Children can mount before the containing Form hook.
      queueMicrotask(() => {
        const session = this._sessionRoot.brandoSession
        if (this._destroyed || (this._instance && !this._goes) || this._input.brandoText?.tiptap === this) return
        this._session = session
        if (this._goes) this._before ??= this._editor?.getHTML()
        if (!session?.bind(this._input, this)) this.startEditor()
      })
    } else this.startEditor()
  },

  // The editor stays until the next one is there, and can be written in: for a shared text
  // that is when the server has answered. But not when its input is another row's now, or
  // the text is another.
  restartEditor({ afresh = false } = {}) {
    if (this._destroyed || this._preview) return
    this._session?.release(this._input)
    this._session = null
    this._collaboration = null
    this._unsupported = false
    this._goes = !!this._instance
    if (afresh) this.stopEditor()
    this.mount()
  },

  // Gives what was in it, and what it had `before` it began to wait for the next
  stopEditor() {
    const editor = this._editor
    const last = editor && { html: editor.getHTML(), doc: editor.getJSON(), before: this._before }
    if (editor?.isFocused) {
      const { from, to } = editor.state.selection
      this._restoreSelection = { from, to }
      this._activating = true
    }
    if (this._instance) unmount(this._instance)
    this._editor = this._instance = this._before = null
    this._goes = false
    return last
  },

  // What is being composed in the editor comes first
  whenComposed(action) {
    if (this._editor?.view.composing) this.el.addEventListener('compositionend', () => queueMicrotask(action), { once: true })
    else action()
  },

  startEditor(collaboration, unsupported = false, onReady) {
    const last = this.stopEditor()
    this._collaboration = collaboration
    this._unsupported = !!unsupported
    this._configuration = this.configuration()
    this._input = this.el.querySelector('.tiptap-text')
    this._shown = this._input.value
    this._field = this.el.dataset.tiptapType === 'rich_text' ? this._input.name : this.el.closest('.blocks-wrapper')?.dataset.blockField
    const onToggle = markType => (_href, _target, _identifier) => {
      const editor = this._editor
      if (!editor?.isEditable) return
      if (editor.isActive('link') && editor.state.selection.empty) editor.commands.extendMarkRange('link')
      this._linkRange = captureRange(editor)
      this._linkRequest = crypto.randomUUID()
      const attrs = editor.getAttributes('link')
      const scope = this.el.closest('.brando-form') || this._input.form || this.el
      const anchors = [...scope.querySelectorAll('[data-type="jump-anchor"][id], [data-block-anchor]')].map(el => el.id || el.dataset.blockAnchor).filter(Boolean)
      this.pushEditorEvent('tiptap_link_dialog', {
        current_href: attrs.href || '', current_target: attrs.target ?? null, current_rel: attrs.rel || '', current_class: attrs.class || '',
        current_identifier_id: attrs['data-identifier-id'] || null, mark_type: markType, tiptap_id: this.el.id, request_id: this._linkRequest,
        link_text: editor.state.doc.textBetween(this._linkRange.from, this._linkRange.to), has_selection: !editor.state.selection.empty, anchors,
        appearances: ['link', 'button'].filter(type => resolveCapabilities(this.el.dataset.tiptapExtensions).includes(type) || (type === 'button' ? String(attrs.class || '').split(/\s+/).includes('action-button') : editor.isActive('link'))),
      })
    }
    this._instance = mount(TipTap, {
      target: this.el.querySelector('.tiptap-target'),
      props: {
        // Its own text as it is: HTML has no space at the end
        collaboration, content: !collaboration && last && last.html === this._input.value ? last.doc : this._input.value || '', extensions: this.el.getAttribute('data-tiptap-extensions'), styles: this.el.dataset.tiptapStyles,
        labels: readJSON(this.el.dataset.tiptapLabels), labelMode: this.el.dataset.tiptapLabelMode || 'compact', typography: readJSON(this.el.dataset.tiptapTypography),
        accessibility: this._a11y(),
        onFocus: () => this.pushEditorEvent('focus', { field: this._field }),
        // The hidden input carries phx-debounce but never has focus itself, so
        // leaving the editor must flush it: otherwise a click on Done, Duplicate
        // or Add is answered first and the late change re-casts the form from
        // params that predate it. LiveView sends a pending debounce on the
        // input's blur event, and does nothing when none is pending. One that is
        // committed here is not when the server has all that was typed in it: it can
        // have another's by now.
        //
        // An entry's rich text field then tells the form it was left, as
        // `FieldBase` does for other inputs: that releases the field the other
        // editors see locked.
        onBlur: () => {
          const commits = this.el.dataset.footnotes === 'true' || this.el.closest('.block-slot-drawer')
          if (commits && !this.el.closest('[phx-hook="Brando.Form"]')?.brandoSettled?.(this._input)) this.commitInput()
          else this._input.dispatchEvent(new Event('blur'))
          const entryForm = this.el.dataset.tiptapType === 'rich_text' && !this.el.closest('[data-block-uid]') && this.el.closest('.brando-form')
          if (entryForm) this.pushEventTo(entryForm, 'blur', { field: this._field })
        },
        onToggleLink: onToggle('link'), onToggleButton: onToggle('button'),
        footnotes: this.el.dataset.footnotes === 'true', footnoteLabels: readFootnoteLabels(this.el),
        onOpenFootnote: (uid, number) => this.openFootnote(uid, number),
        aiEnabled: this.el.dataset.tiptapAi === 'true',
        canAddNote: () => !!app.notes?.canAddText(this.el),
        onAddNote: ({ from, to, text }) => this.addNote(from, to, text),
        onGenerateAi: payload => this.pushEditorEvent('tiptap_ai_generate', { ...payload, tiptap_id: this.el.id, ref_name: this.el.dataset.footnoteRef, field_name: this._input.name, field_key: this.el.dataset.tiptapField }),
        onCancelAi: request_id => this.pushEditorEvent('tiptap_ai_cancel', { request_id, tiptap_id: this.el.id }),
        onEditorCreated: editor => {
          this._editor = editor
          const restored = this._restoreSelection
          const { at, carried } = collaboration && last?.before != null ? this.carryOver(last) : { at: pos => pos, carried: true }
          if (restored) { editor.commands.setTextSelection({ from: at(restored.from), to: at(restored.to) }); this._restoreSelection = null }
          editor.on('transaction', ({ transaction }) => {
            this._linkRange = mapRange(this._linkRange, transaction)
            this._footnoteRange = mapRange(this._footnoteRange, transaction)
            this._noteRanges.forEach((range, token) => this._noteRanges.set(token, mapRange(range, transaction)))
          })
          this.updateEditable()
          onReady?.(carried)
          queueMicrotask(() => {
            if (this._destroyed || this._editor !== editor) return
            this.updateFootnoteNumbers()
            if (this._activating) {
              this._activating = false
              const signal = this._activateSignal
              this._activateSignal = null
              if (!this.locked() && !signal?.aborted) {
                const point = this._activatePoint
                const { left, right, top } = editor.view.dom.getBoundingClientRect()
                // Beside a line is at its end or start: the preview can be wider than the editor
                const position = point && editor.view.posAtCoords({ left: Math.max(left, Math.min(point.left, right - 1)), top: top + point.offset })
                if (signal) this.focusNow(Selection.atStart(editor.state.doc))
                // Started over where its editor was writing
                else if (restored) this.focusNow()
                else editor.commands.focus(position?.pos ?? 'end')
                this._activateAction?.()
              }
              this._activateAction = null
              this._activatePoint = null
              this.activated()
            }
          })
        },
        tiptapInput: this._input,
      },
    })
    if (unsupported) this._instance.showError(unsupported)
  },

  carryOver({ before, doc }) {
    const { schema, state, options, view } = this._editor
    const { tr } = state
    const carry = carryOver(createDocument(before, schema, options.parseOptions), schema.nodeFromJSON(doc), tr)
    if (tr.docChanged) view.dispatch(tr)
    return carry
  },

  // A nested RenderVar is a presentation component. Editor actions belong to
  // the explicitly targeted component or the field's form owner, just like
  // validation. Resolve each time so LiveView patches cannot leave a stale CID.
  pushEditorEvent(name, payload, callback) {
    const form = this._input?.form
    const target = this.el.getAttribute('phx-target') || form?.getAttribute('phx-target') || form || this.el
    return this.pushEventTo(target, name, payload, callback)
  },

  accessibility() {
    const label = this.el.dataset.tiptapLabel || this.el.closest('.field-wrapper')?.querySelector('.control-label')?.textContent?.trim() || 'Text'
    return { 'aria-label': label, 'aria-describedby': this.el.dataset.tiptapDescribedby || '', 'aria-invalid': this.el.dataset.tiptapInvalid || 'false', 'aria-required': this.el.dataset.tiptapRequired || 'false' }
  },

  // Remembers what the editor was last given, so `updated()` can tell an
  // actual attribute change from the patch that merely touched this element.
  _a11y() {
    const a11y = this.accessibility()
    this._a11yKey = JSON.stringify(a11y)
    return a11y
  },

  updateEditable() {
    // In a closed form it goes on following the text it is bound to
    const locked = this.locked() || !!this.el.closest('[data-closed]')
    this._preview?.setLocked(locked)
    if (this._editor && !this._editor.isDestroyed && this._editor.isEditable === locked) {
      this._editor.setEditable(!locked, false)
      this._editor.view.dispatch(this._editor.state.tr.setMeta('brando:editable', !locked))
    }
  },

  // An entry form's rich text (a field, a subform row's field, a page
  // variable; not a block's) shows what its hidden input holds. The server
  // writes the input when it changes the text (another editor's change,
  // Translate with AI, a replaced form), and a row's input is the one its row
  // draws wherever the row has moved, so no event has to find the editor.
  // `pendingInputs` keeps the input from taking a value older than what this
  // editor typed; the server holds another editor's change to the field this
  // editor is in until it leaves it.
  //
  // Only an input the server hears from: one in a form with `phx-change`.
  // A popover's input (a gallery caption, `input_form`) names no form, and an
  // object config's form sends its values on Save: what the server renders
  // into those is the stored text, never a change to show, and
  // `followInput()` puts the editor's text back.
  entryRichText() {
    return this.el.dataset.tiptapType === 'rich_text' && !this.el.closest('[data-block-uid]') && !!this._input.form?.hasAttribute('phx-change')
  },

  followInput() {
    if (this._collaboration || this._input.brandoText) return
    if (this.el.dataset.tiptapType !== 'rich_text' || this.el.closest('[data-block-uid]')) {
      // A block's editor in use shows its own text until it's left
      // (`Presence/pendingInputs.js`). Its input has that too: what is typed next would
      // else be over the server's text, as if that had been seen.
      if (inUse(this._input)) this._input.value = this._shown
      return
    }
    // A form that is not followed is read on Save (the gallery caption's
    // popover, an object config's form): its input keeps the editor's text,
    // not the stored one a patch renders into it.
    if (!this.entryRichText()) { this._input.value = this._shown; return }
    // Rejoining: the input keeps what the editor shows, and the recovered
    // form's patch is compared with that (`Presence/pendingInputs.js` would
    // otherwise take the recovered text for a stale keystroke of this
    // editor's and keep the saved one). What the patches wrote, and how
    // many there were, is remembered for `reconnected()`.
    if (this._held) {
      this._heldValue = this._input.value
      this._heldPatches++
      this._input.value = this._shown
      // The hold is for a rejoin, whose patches and `reconnected()` run in
      // one task. A patch while the socket is connected that no
      // `reconnected()` follows ends it: LiveView puts a view whose nested
      // view cannot join in a permanent error state, which disconnects its
      // hooks and keeps patching them.
      if (this.liveSocket.isConnected()) {
        clearTimeout(this._holdTimer)
        this._holdTimer = setTimeout(() => this._held && this.release(this._heldValue))
      }
      return
    }
    if (this._input.value === this._shown) return
    this.replaceContent()
  },

  // A rejoin patches in the saved entry and then the recovered form, and
  // calls `reconnected()` after both: following the first would replace a
  // text the second gives back (resetting its undo history and moving the
  // cursor). LiveView applies the recovered form right after the saved
  // entry, so a patch after the first is the recovery's. It draws no input
  // it leaves as the first had it, so the server also says that it has
  // recovered the form (`b:form_recovered`). The recovery's answer is put in
  // once, whether it changed this input (another editor's change while
  // this one was away, a removed row above) or left the saved entry's text
  // (another editor's change saved while this one was away), and replaces
  // the document if it differs from what the editor shows; the editor's
  // own text given back leaves it alone. The saved entry alone is not
  // taken: a recovered form that arrives after the rejoin is followed as
  // any other patch.
  disconnected() {
    // LiveView drops outstanding refs on rejoin without resolving their
    // promises. The recovered form takes over from the interrupted change.
    pending.answered(this._input)
    this._committed?.()
    clearTimeout(this._holdTimer)
    if (!this._held) { this._heldValue = null; this._heldPatches = 0 }
    this._held = true
  },

  reconnected() {
    // LiveView has had the answer to the form as it was, before it says so. What is typed in
    // an entry has an answer of its own (`Form/draftRecovery.js`).
    if (!unheard(this._input)) pending.answered(this._input)
    this.release(this._heldPatches > 1 ? this._heldValue : null)
    // The Form hook may already have switched this editor to local mode
    // on disconnect. Rejoin even if the old collaboration is gone.
    if (!this._input.brandoText && (this._collaboration || this._sessionRoot?.dataset.textSession || this._session)) {
      this.restartEditor()
    }
  },

  release(value) {
    clearTimeout(this._holdTimer)
    this._held = false
    this._heldValue = null
    this._heldPatches = 0
    if (value != null && this.entryRichText()) this._input.value = value
    this.followInput()
  },

  updated() {
    this.followInput()
    this.renderPreview()
    if (this._editor && this.configuration() !== this._configuration) {
      if (this._collaboration || this._goes) return this.restartEditor()
      // A schema/configuration change is deliberate (e.g. module preview).
      // Preserve the document, but do not replay history under different rules.
      const selection = this._editor.state.selection
      unmount(this._instance)
      this._editor = null
      this._restoreSelection = { from: selection.from, to: selection.to }
      this.mount()
      this._linkRange = null; this._footnoteRange = null
    }
    // `setOptions` reaches ProseMirror's `view.setProps` -> `updateState`,
    // which reads scroll geometry and so forces a synchronous layout of the
    // whole document. LiveView calls `updated()` on every hook in a patch, so
    // doing this unconditionally costs one full-document reflow per editor:
    // on an entry with 155 editors the first patch spent ~57s in layout.
    // The attributes almost never change, so only pay for it when they do.
    if (this._editor && JSON.stringify(this.accessibility()) !== this._a11yKey) {
      const a11y = this._a11y()

      this._editor.setOptions({
        editorProps: {
          ...this._editor.options.editorProps,
          attributes: { ...this._editor.options.editorProps.attributes, ...a11y }
        }
      })
    }

    this.updateEditable()
    this.observeEditable?.()
    // Scoped to `.blocks-wrapper`, so this walks every block on the page. Run
    // it for an editor that carries footnotes, and for one that just lost its
    // last — the numbering of the others depends on both.
    this.updateFootnoteNumbers()
  },

  configuration() { return ['tiptapExtensions', 'tiptapStyles', 'tiptapTypography', 'footnotes', 'tiptapAi'].map(key => this.el.dataset[key] || '').join('\u001f') },

  clearEditor() {
    if (!this._editor?.isEditable || this.locked()) return false
    // ySync ignores an empty first update as the editor's placeholder.
    // Let it see the bound document before an immediate reset empties it.
    if (this._collaboration) this._editor.view.dispatch(this._editor.state.tr)
    return this._editor.commands.clearContent(true)
  },

  setupHandlers() {
    this._handlers.push(this.handleEvent(`b:tiptap:set_link:${this.el.id}`, payload => {
      if (payload.request_id && payload.request_id !== this._linkRequest) return
      if (payload.cancel || payload.closed) { this._instance?.linkClosed?.(); this._linkRange = null; return }
      const editor = this._editor, range = this._linkRange
      const request_id = this._linkRequest
      const result = applied => {
        const acknowledge = () => this.pushEditorEvent('tiptap_link_result', { request_id, applied })
        // The dialog must not finish before a block's owner has the new HTML.
        // Its normal debounced change can otherwise arrive after an immediate save.
        if (applied && this._input.form) this.commitInput(acknowledge)
        else acknowledge()
      }
      if (!editor?.isEditable || !range?.valid) { result(false); return }
      const chain = editor.chain().setTextSelection({ from: range.from, to: range.to })
      if (payload.unset) result(chain.unsetLink().run())
      else {
        const href = normalizeUrl(payload.href)
        if (!href) { result(false); return }
        const attrs = { href, target: payload.target ?? null, rel: payload.rel ?? null, class: linkClass(payload.class, payload.mark_type === 'button'), 'data-identifier-id': payload.identifier_id ? String(payload.identifier_id) : null }
        // Preserve marks and wording unless the author explicitly changes text.
        const previousText = editor.state.doc.textBetween(range.from, range.to)
        const text = payload.link_text || previousText || href
        const applied = range.from === range.to || text !== previousText
          ? chain.insertContent({ type: 'text', text, marks: [{ type: 'link', attrs }] }).run()
          : chain.setLink(attrs).run()
        result(applied)
      }
      this._linkRange = null
    }))
    this._handlers.push(this.handleEvent(`b:tiptap:insert_footnote:${this.el.id}`, ({ uid, restore }) => {
      if (!this._editor && restore) { this.activate(null, () => this._insertFootnote({ uid, restore })); return }
      this._insertFootnote({ uid, restore })
    }))
    this._insertFootnote = ({ uid, restore }) => {
      if (!this._editor?.isEditable) return
      const range = this._footnoteRange || (restore ? captureRange(this._editor, { from: this._editor.state.selection.to, to: this._editor.state.selection.to }) : null)
      if (!range?.valid) { this._instance.showError?.(); return }
      this._footnoteRange = null
      const chain = this._editor.chain()
      if (restore) chain.focus()
      chain.insertContentAt(range.to, { type: 'footnote', attrs: { uid } }, { updateSelection: false }).run()
      renumberFootnotes(this.el)
      // A restored note stays closed. A new one is open: on to its own text,
      // once the server has this one with its marker.
      if (restore) { this.commitInput(); return }
      // A connection lost on the way brings no reply: go on without it.
      const committed = new Promise(resolve => {
        this._committed = resolve
        this.commitInput(resolve)
      })
      visitBlock(uid, note => note && committed.then(() => {
        const text = note.querySelector('[data-name="TipTap"]')
        return { to: text || note.querySelector('.block-slot-drawer'), focus: text }
      }), { focus: true })
    }
    this._handlers.push(this.handleEvent('b:form_recovered', ({ form }) => {
      if (this._held && this._heldPatches && this._input.form?.id === form) this._heldPatches++
    }))
    this._handlers.push(this.handleEvent(`b:tiptap:ai:${this.el.id}`, payload => this._instance?.receiveAi?.(payload)))
    this._handlers.push(this.handleEvent(`b:tiptap:note:${this.el.id}`, ({ token, note_id }) => {
      const range = this._noteRanges.get(token)
      this._noteRanges.delete(token)
      if (!note_id || !range?.valid || !this._editor?.isEditable) return
      const applied = this._editor.chain().setTextSelection({ from: range.from, to: range.to }).setMark('noteAnchor', { id: String(note_id) }).run()
      if (applied) this.commitInput()
    }))
    this._handlers.push(this.handleEvent('b:tiptap:update', payload => { if (payload.id === this.el.id) this.replaceContent(payload) }))
    this._clearListener = () => {
      if (this.locked()) return
      if (this._editor) this.clearEditor()
      else { write(this._input, ''); this._input.dispatchEvent(new Event('input', { bubbles: true })); this.renderPreview(); this.updateFootnoteNumbers() }
    }
    this._aiListener = () => this.activate(null, () => this._instance?.openAi?.())
    this._activateListener = event => this.activate(null, null, event.detail?.signal)
    this._compositionEnd = () => { if (this._pendingReplacement) { const payload = this._pendingReplacement; this._pendingReplacement = null; this.replaceContent(payload) } }
    // What this editor writes to its input (typing, clearing) is shown already.
    this._inputListener = event => {
      if (event.target !== this._input) return
      this._shown = this._input.value
      this._pendingReplacement = null
    }
    this.el.addEventListener('input', this._inputListener)
    this.el.addEventListener('brando:tiptap:clear', this._clearListener)
    this.el.addEventListener('brando:tiptap:ai', this._aiListener)
    this.el.addEventListener('brando:tiptap:activate', this._activateListener)
    // Another editor's value (`Form/draftRecovery.js`): show what the input now holds.
    this._syncListener = () => this.replaceContent()
    this.el.addEventListener('brando:tiptap:sync', this._syncListener)
    this.el.addEventListener('compositionend', this._compositionEnd)
    this._lockObserver = new MutationObserver(() => this.updateEditable())
    this.observeEditable()
  },

  observeEditable() {
    if (!this._lockObserver) return
    this._lockObserver.disconnect()
    // Locks live on ancestors. Do not subscribe every editor to every sibling
    // editor's selection classes and other subtree decorations.
    let ancestor = this.el
    while (ancestor && ancestor !== document.body) {
      this._lockObserver.observe(ancestor, { attributes: true, attributeFilter: ['class', 'data-closed', 'data-presence-locked', 'data-tiptap-readonly'] })
      ancestor = ancestor.parentElement
    }
  },

  replaceContent({ html, revision, epoch } = {}) {
    if (this._collaboration || this._input.brandoText) return
    if (epoch != null && epoch !== this._epoch) { this._epoch = epoch; this._revision = -1 }
    if (this._destroyed || revision != null && revision <= this._revision) return
    if (this._editor?.view.composing) {
      if (revision == null || this._pendingReplacement?.revision == null || epoch !== this._pendingReplacement.epoch || revision > this._pendingReplacement.revision) this._pendingReplacement = { html: html ?? this._input.value, revision, epoch }
      // The next letter is over what the editor shows, and then this isn't put in
      this._input.value = this._shown
      return
    }
    if (revision != null) this._revision = revision
    // The targeted event follows the patch. Respect the same pending edit
    // even when the incoming source renders as the document already shown.
    if (html != null) {
      if (this.entryRichText() && pending.keepsRichText(this._input, { value: html })) return
      this._input.value = html
    }
    // Drawn again with what this editor has written there. Starting over from that would
    // take a space at the end of the text with it, which is none in HTML.
    if (this._editor && this._input.value === this._shown) return
    this._shown = this._input.value
    if (!this._editor) {
      this.renderPreview()
      this.updateFootnoteNumbers()
      this.updateEditable()
      return
    }
    const doc = createDocument(this._shown, this._editor.schema, this._editor.options.parseOptions)
    const { tr, doc: shown } = this._editor.state
    if (doc.eq(shown)) return
    // Around what stays, the selection and the history do too
    const start = shown.content.findDiffStart(doc.content)
    const { a, b } = shown.content.findDiffEnd(doc.content)
    const both = Math.max(0, start - Math.min(a, b))
    if ((start > 1 || a < shown.content.size - 1) && tr.replace(start, a + both, doc.slice(start, b + both)).doc.eq(doc)) {
      this._editor.view.dispatch(tr.setMeta('addToHistory', false).setMeta('preventUpdate', true))
      renumberFootnotes(this.el)
      return
    }
    this._linkRange = null; this._footnoteRange = null
    const state = EditorState.create({ schema: this._editor.schema, doc, plugins: this._editor.state.plugins, selection: Selection.near(doc.resolve(Math.min(this._editor.state.selection.from, doc.content.size))) })
    this._editor.view.updateState(state)
    this._editor.emit('transaction', { editor: this._editor, transaction: state.tr.setMeta('brando:replacement', true) })
    renumberFootnotes(this.el)
  },

  // Compatibility for the application's existing scoped replacement events.
  // Equivalent echoes and unrelated updates never destroy the Editor/history.
  remount() { this.replaceContent() },

  commitInput(onCommitted = () => {}) {
    if (this._collaboration || this._input.brandoText || this._unsupported) { onCommitted(); return }
    const input = this._input, form = input?.form
    if (!form || !this._editor || this._destroyed) return
    input.dispatchEvent(new CustomEvent(ONE_INPUT, { bubbles: true }))
    const fields = Array.from(new FormData(form)).filter(([, value]) => typeof value === 'string')
    const typed = form.closest('[phx-hook="Brando.Form"]')?.brandoSent?.(input)
    if (typed) fields.push(['__entry_typed', JSON.stringify(typed)])
    const answer = new Promise(resolve => {
      this.pushEditorEvent('commit_tiptap', { form: new URLSearchParams(fields).toString(), target: input.name.match(/[^\[\]]+/g) }, reply => {
        resolve()
        onCommitted(reply)
      })
    })
    pending.sent(input, answer)
  },

  destroyed() {
    this._destroyed = true
    this.activated()
    this._sessionRoot?.removeEventListener('brando:text-session', this._sessionChanged)
    this._session?.release(this._input)
    clearTimeout(this._holdTimer)
    this._lockObserver?.disconnect()
    this.el.removeEventListener('input', this._inputListener)
    this.el.removeEventListener('brando:tiptap:clear', this._clearListener)
    this.el.removeEventListener('brando:tiptap:ai', this._aiListener)
    this.el.removeEventListener('brando:tiptap:activate', this._activateListener)
    this.el.removeEventListener('brando:tiptap:sync', this._syncListener)
    this.el.removeEventListener('compositionend', this._compositionEnd)
    this._handlers.forEach(ref => this.removeHandleEvent?.(ref))
    const index = app.components.indexOf(this)
    if (index >= 0) app.components.splice(index, 1)
    this._preview?.destroy()
    if (this._instance) unmount(this._instance)
  },
})
