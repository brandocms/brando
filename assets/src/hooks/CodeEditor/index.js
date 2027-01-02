import { Dom } from '@brandocms/jupiter'

import { Annotation, EditorState } from '@codemirror/state'
import { keymap } from '@codemirror/view'
import { indentWithTab } from '@codemirror/commands'
import { EditorView, basicSetup } from 'codemirror'
import { html } from '@codemirror/lang-html'
import { flushInput } from '../Form/saveForm'
import { unheard } from '../../Presence/unstored'
import { trackFieldEdits } from '../TransformerFields'

const serverUpdate = Annotation.define()

export default (app) => ({
  mounted() {
    this.serverValue = this.el.dataset.value
    this.initialize()
    this.edits = trackFieldEdits(this.$input)
    this.el.addEventListener('brando:heard', ({ detail }) => this.updated(detail.instead))
    // A toolbar click leaves CodeMirror, but LiveView's debounced change
    // belongs to the hidden textarea, which never receives a real blur.
    this.view.contentDOM.addEventListener('blur', () => flushInput(this.$input))
  },

  // `instead`: what its editor wrote isn't there, also where that is what it showed before
  updated(instead) {
    // Until the server has answered a page that is back, it shows what its editor wrote
    if (unheard(this.$input)) return

    const value = this.el.dataset.value ?? ''
    const echo = !instead && (value === this.serverValue || this.edits?.returned(value))
    this.serverValue = value
    if (echo) {
      // A patch may restore the textarea's server HTML while the editor still
      // has a local edit waiting for its debounce. Keep the submitted value in sync.
      this.$input.value = this.view.state.doc.toString()
      return
    }

    this.$input.value = value
    if (value !== this.view.state.doc.toString()) {
      this.view.dispatch({
        changes: { from: 0, to: this.view.state.doc.length, insert: value },
        annotations: serverUpdate.of(true)
      })
    }
  },

  destroyed() {
    this.edits?.destroy()
    this.view?.destroy()
  },

  syncInput() {
    return (transaction) => {
      this.view.update([transaction])
      if (!transaction.changes.empty && !transaction.annotation(serverUpdate)) {
        this.$input.value = this.view.state.sliceDoc()
        this.$input.dispatchEvent(new Event('input', { bubbles: true }))
      }
    }
  },

  initialize() {
    this.$containerEl = Dom.find(this.el, '.editor')
    this.$input = Dom.find(this.el, 'textarea')

    this.view = new EditorView({
      dispatch: this.syncInput(),
      parent: this.$containerEl,
      state: EditorState.create({
        doc: this.$input.value,
        extensions: [
          basicSetup,
          EditorView.theme({
            '&': {
              fontSize: '13px',
              border: '1px solid var(--brando-input-border)',
            },
            '.cm-content': {
              fontFamily: 'var(--brando-font-mono)',
              minHeight: '200px',
            },
            '.cm-gutters': {
              minHeight: '200px',
            },
            '.cm-scroller': {
              overflow: 'auto',
              maxHeight: '600px',
            },
          }),
          keymap.of([indentWithTab]),
          EditorState.tabSize.of(4),
          html(),
        ],
      }),
    })
  },
})
