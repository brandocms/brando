import { Dom } from '@brandocms/jupiter'

import { Annotation, EditorState } from '@codemirror/state'
import { keymap } from '@codemirror/view'
import { indentWithTab } from '@codemirror/commands'
import { EditorView, basicSetup } from 'codemirror'
import { html } from '@codemirror/lang-html'
import { flushInput } from '../Form/saveForm'
import { keeps } from '../../Presence/unstored'

const serverUpdate = Annotation.define()
// A text of only white space is none to Ecto, and comes back empty
const BLANK = /^\p{White_Space}+$/u

export default (app) => ({
  mounted() {
    this.serverValue = this.el.dataset.value
    // The texts it has had since the one that the server drew last, and no more than 50
    this.texts = []
    this.initialize()
    this.el.addEventListener('brando:heard', ({ detail }) => this.updated(detail.instead))
    // A toolbar click leaves CodeMirror, but LiveView's debounced change
    // belongs to the hidden textarea, which never receives a real blur.
    this.view.contentDOM.addEventListener('blur', () => flushInput(this.$input))
  },

  // `instead`: what its editor wrote isn't there, also where that is what it showed before
  updated(instead) {
    const value = this.el.dataset.value ?? ''
    // What is drawn can be one from before the last that its editor wrote. In a page that is
    // back it can also be a colleague's, while the server hasn't heard what was written since.
    const own = this.texts.findIndex(text => (BLANK.test(text) ? '' : text) === value) + 1
    if (own) this.serverValue = value
    this.texts.splice(0, own)
    if (!instead && (value === this.serverValue || keeps(this.$input))) {
      // A patch may restore the textarea's server HTML while the editor still
      // has a local edit waiting for its debounce. Keep the submitted value in sync.
      this.$input.value = this.view.state.doc.toString()
      return
    }

    this.serverValue = value
    this.texts = []
    this.$input.value = value
    if (value !== this.view.state.doc.toString()) {
      this.view.dispatch({
        changes: { from: 0, to: this.view.state.doc.length, insert: value },
        annotations: serverUpdate.of(true)
      })
    }
  },

  destroyed() {
    this.view?.destroy()
  },

  syncInput() {
    return (transaction) => {
      this.view.update([transaction])
      if (transaction.changes.empty) return
      if (!transaction.annotation(serverUpdate)) {
        this.$input.value = this.view.state.sliceDoc()
        this.texts = [...this.texts.slice(-49), this.$input.value]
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
