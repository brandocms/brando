import tippy from 'tippy.js'
import draftRecovery, { showIn } from './draftRecovery'
import saveForm, { guardCollection } from './saveForm'
import sendOneInput from './oneInput'
import { textSession } from '../../Presence/textSession'
import formTabs from './tabs'
import carryOpen from './carryOpen'
import { matches } from '../../shortcuts/registry'
import locateBlock from './locateBlock'
import visitBlock, { expectVisit, visitField } from './visitBlock'
import dirtyFields from '../../Presence/dirtyFields'
import pending from '../../Presence/pending'
import { TEXTS } from '../../Presence/plainText'
import follow from '../../Presence/follow'
import { holdPlace } from '../../keepPlaces'
import notes from '../../Notes'
import trackColleagues, { entryLabel, getPresenceColor } from '../../Presence/fieldPresence'

// The server answers these with the block they added, moved or put back.
const NAMES_A_BLOCK = /^(insert_|paste_|duplicate_block|undo_structure|redo_structure|restore_block|start_from_template)/

export default (app) => ({
  mounted() {
    this.skipKeydown = this.el.hasAttribute('data-skip-keydown')
    this.$form = this.el.querySelector('form.main-form')
    this.saveRequested = ({ detail }) => saveForm(this, this.$form, detail)
    this.el.addEventListener('brando:save-entry', this.saveRequested)
    this.beforeCollection = event => guardCollection(this.$form, event)
    this.el.addEventListener('click', this.beforeCollection, true)
    this.$form.addEventListener('submit', this.beforeCollection, true)
    // The continuation can overtake a debounced validation or a bind.
    // Count local input even in a widget that stops the event bubbling.
    // Bound documents report their own local changes, including undo.
    this.$form.brandoInputRevision = 0
    // A retry or LiveView's form recovery sends the same stamp. Sequence
    // numbers identify input within this editor, never order two editors.
    const stream = crypto.randomUUID?.()
    const operation = this.$form.elements.namedItem('__entry_operation')
    const inputSeen = new WeakSet()
    this.stamp = () => `${stream}:${this.$form.brandoInputRevision}`
    const typed = target => this.draftRecovery?.typed(target, this.stamp())
    this.trackInput = event => {
      const { target, type } = event
      if (target.brandoText?.binding) return this.trackBound(target, type, typed)
      // Some custom controls only dispatch change. A native control's
      // change on blur must not advance the identity of an earlier input.
      if (type === 'change' && inputSeen.delete(target)) {
        // LiveView and a card can send the text once more here
        if (this.draftRecovery?.apart(target)) event.stopPropagation()
        return
      }
      if (type === 'input') inputSeen.add(target)
      if (target.dataset?.entryRetained) delete target.dataset.entryRetained
      if (target.form === this.$form || target.form?.getAttribute('phx-change') === 'validate_block') this.markInput()
      if (stream && operation && target.form === this.$form) {
        operation.value = this.stamp()
        if (this.offline) pending.offline(target, this.$form.brandoInputRevision)
      }
      // The browser's word that LiveView has sent a widget's own change isn't
      // typing (`PublishInput`)
      if (stream && !target.form?.hasAttribute('phx-value-_publish_input')) typed(target)
    }
    this.el.addEventListener('input', this.trackInput, true)
    this.el.addEventListener('change', this.trackInput, true)
    this.stopTrimming = sendOneInput(this.el, this.$form)
    this.textSession()
    this.$input = this.$form.querySelector('input')
    this.submitListenerEvent = this.submitListener.bind(this)
    this.draftRecovery = draftRecovery(this)
    // A slug that follows its source has no typing of its own (hooks/Slug)
    this.$form.brandoFollows = (input, name, value) => this.draftRecovery.follows(input, name, value)
    // On a screen that stays open when it is saved there is nothing to ask
    if (this.el.hasAttribute('data-save-closes')) this.$form.brandoMayClose = () => this.draftRecovery.mayClose()
    // What the server has in an input that its editor hasn't typed in (`Presence/theirs.js`)
    this.el.brandoShow = (input, value) => this.draftRecovery.show(input, value)
    // A rich text's own push of its form (`commitInput` in hooks/TipTap)
    this.el.brandoSent = input => this.draftRecovery.sent(input)
    // A card's push of what was typed in it (hooks/TransformerFields), which `params` has:
    // the server can have drawn another text in the input since
    this.el.brandoPush = (inputs, params) => {
      if (inputs.length === 0) return {}
      const push = this.draftRecovery.number()
      const values = new URLSearchParams(params)
      const typed = inputs.flatMap(input => {
        const says = this.draftRecovery.sent(input, push)
        return says ? [{ ...says, value: values.get(input.name) }] : []
      })
      return { push, typed, ...(stream && { operation: this.stamp() }) }
    }
    this.tabs = formTabs(this)
    this.open = carryOpen(this)
    this.stopLocatingBlock = locateBlock(this)
    // The outline asks here, and the server for a block it has just added,
    // moved or put back. Its answer can come after a later move of this editor.
    this.onVisitBlock = ({ detail }) => visitBlock(detail.uid)
    this.el.addEventListener('brando:visit-block', this.onVisitBlock)
    // An input of the entry's by its name (an image's is its id's), and the row it is in:
    // the first one there when it is about the row, or about a list
    this.onVisitField = ({ detail: { name, row } }) => {
      const names = [name, name.replace(/\]$/, '_id]')]
      const named = el => el.name?.replace(/\[\d+\]/g, '[]')
      const within = name.endsWith('[]') ? name : `${name}[`
      const input = Array.from(this.$form.elements).find(el => (names.includes(named(el)) || named(el)?.startsWith(within)) &&
        (!row || el.closest('[data-row-key]')?.dataset.rowKey === row))
      const field = input?.closest('.field-wrapper') || input
      if (field) visitField(field, () => ({ align: 'center' }))
    }
    this.el.addEventListener('brando:visit-field', this.onVisitField)
    this.onPush = ({ detail }) => {
      if (NAMES_A_BLOCK.test(detail.event)) this.visitAnswer = expectVisit()
    }
    this.el.addEventListener('phx:push', this.onPush, true)
    this.handleEvent('b:visit_block', ({ uid }) => this.visitAnswer?.(uid))
    this.dirtyFields = dirtyFields(this)
    this.presence = trackColleagues(this)
    this.follow = follow(this)
    this.notes = notes(this)
    app.notes = this.notes
    // A conditional field can mount in a patch confined to Fields.
    // The form hook gets no updated() for that patch.
    this.$form.brandoDecorateField = wrapper => {
      const label = wrapper.querySelector(':scope > .label-wrapper > [data-field-presence]')
      if (!label) return
      this.dirtyFields.decorateField(label)
      this.notes.decorateField()
    }
    // A block name too long for its header ends in an ellipsis (Block.css);
    // hovering it shows it whole. Set as it is hovered, so a patch that drops
    // the title costs nothing and the next hover has the current name.
    this.onBlockNameHover = event => {
      const name = event.target.closest?.('.block-toolbar .block-name')
      if (!name) return
      const text = name.scrollWidth > name.clientWidth ? name.textContent.replace(/\s+/g, ' ').trim() : ''
      if (text && name.title !== text) name.title = text
      else if (!text && name.hasAttribute('title')) name.removeAttribute('title')
    }
    this.el.addEventListener('mouseover', this.onBlockNameHover)

    // Keep the measurement outside LiveView's patched inline attributes.
    this.toolbarStyle = document.createElement('style')
    document.head.appendChild(this.toolbarStyle)
    this.toolbarStyle.sheet.insertRule(`#${CSS.escape(this.el.id)} {}`)
    const toolbarRule = this.toolbarStyle.sheet.cssRules[0].style
    this.updateToolbarOffset = () => {
      const toolbar = this.el.querySelector('.form-content > .form-tabs')
      if (toolbar !== this.$toolbar) {
        this.toolbarObserver.disconnect()
        this.$toolbar = toolbar
        if (toolbar) this.toolbarObserver.observe(toolbar)
      }
      if (!toolbar) return
      const height = toolbar.getBoundingClientRect().height
      if (!height) return
      const top = parseFloat(getComputedStyle(toolbar).top) || 0
      const offset = `${top + height + 8}px`
      if (toolbarRule.getPropertyValue('--form-toolbar-offset') !== offset) {
        toolbarRule.setProperty('--form-toolbar-offset', offset)
      }
    }
    this.toolbarObserver = new ResizeObserver(this.updateToolbarOffset)
    this.updateToolbarOffset()
    this.observeStuckToolbar()

    if (!this.skipKeydown) {
      window.addEventListener('keydown', this.submitListenerEvent, false)
    }

    this.handleEvent(`b:validate`, (opts) => {
      const scope = opts.scope ? this.$form.querySelector(`#${CSS.escape(opts.scope)}`) : this.$form
      if (!scope) return
      if (Array.isArray(opts.values)) {
        // Transformer rows consume the explicit selection even while a newer
        // validation locks the visible DOM. Ordinary fields still validate
        // through their input below.
        const selection = new CustomEvent('brando:array-selection', {
          bubbles: true,
          cancelable: true,
          detail: { name: opts.target, values: opts.values }
        })
        if (!scope.dispatchEvent(selection)) return
      }
      if (opts.target) {
        const sel = `[name="${opts.target}"]`
        const target = scope.querySelector(sel)
        if (target) {
          if (opts.hasOwnProperty('value')) {
            target.value = opts.value
          }
          target.dispatchEvent(new Event('input', { bubbles: true }))
          return
        }
      }
      this.$input.dispatchEvent(new Event('input', { bubbles: true }))
    })

    this.handleEvent('b:show_drawer', ({ drawer_id }) => {
      const drawer = document.getElementById(drawer_id)
      if (drawer) {
        drawer.dispatchEvent(new CustomEvent('b:ui-surface', {
          bubbles: true, detail: { kind: 'drawer', action: 'show' },
        }))
      }
    })

    // Field presence goes through LiveView's sticky JS commands (this.js())
    // so the patcher itself re-applies it after every morphdom pass — plain
    // classList mutations get wiped whenever the block re-renders (e.g. when
    // the other editor's change arrives here).
    this.handleEvent('b:set_active_block', (presence) => {
      this.presence.inBlock(presence)
      this.follow.seen(presence.user_id)
    })

    this.handleEvent('b:clear_block_lock', ({ uid, user_id }) => {
      this.presence.leftBlock(uid, user_id)
    })

    this.handleEvent('b:clear_user_presence', ({ user_id }) => {
      this.releaseField(`[data-user-id="${CSS.escape(String(user_id))}"]`)

      // Remove block and field presence for this user
      this.presence.gone(user_id)
      this.dirtyFields.clearUser(user_id)
      this.follow.left(user_id)
    })

    this.handleEvent('b:set_dirty_fields', ({ user_id, fields, label }) => {
      this.dirtyFields.set(user_id, fields, label)
    })

    // LiveView leaves a focused input alone. A peer can correct a field
    // that just gained focus because we submitted an invalid form. Keep
    // unsent typing, the selection, and ownership of any Yjs binding.
    this.handleEvent('b:entry_field', ({ form, name, from, to }) => {
      if (this.$form.id !== `${form}_form`) return
      const input = this.$form.elements.namedItem(name)
      if (input && input.type !== 'hidden' && input.value === from && from !== to) showIn(input, to)
    })

    // Another editor's tab moved to an entry field, which is locked for us
    // while they are in it, or left it (`field` is null), which releases it.
    // Locks are per tab: one editor can be in two fields from two tabs.
    this.handleEvent('b:set_active_field', (opts) => {
      const tab = opts.tab
        ? `[data-tab="${CSS.escape(String(opts.tab))}"]`
        : `[data-user-id="${CSS.escape(String(opts.user_id))}"]`

      if (!opts.field) {
        this.releaseField(tab)
        return
      }

      const color = getPresenceColor(opts.user_id)

      const fieldPresence = entryLabel(opts.field)?.querySelector('.field-presence')

      if (fieldPresence) {
        this.presence.inField(opts.user_id, fieldPresence.closest('.field-wrapper'))
        this.follow.seen(opts.user_id)

        // the field this tab was in before
        const otherFieldPresence = document.querySelector(`.field-presence-user${tab}`)

        if (otherFieldPresence) {
          // if it's presence indicator for the same field, just return
          const otherFieldPresenceFor =
            otherFieldPresence.getAttribute('data-presence-for')
          if (otherFieldPresenceFor === opts.field) {
            delete otherFieldPresence.dataset.unheard
            return
          }
          this.releaseField(tab)
        }
        // create a new presence indicator
        const presence = document.createElement('div')
        presence.setAttribute('data-user-id', opts.user_id)
        if (opts.tab) presence.setAttribute('data-tab', opts.tab)
        presence.setAttribute('data-presence-for', opts.field)
        presence.classList.add('field-presence-user')
        presence.style.setProperty('--presence-color', color)
        // The lock belongs to the tab. Another named form can have a
        // different URL and no avatar here, but its blur must still unlock.
        fieldPresence.appendChild(presence)
        // grab the user's avatar from the page presences
        const userAvatar = document.querySelector(
          `.page-presences [data-presence-user-id="${opts.user_id}"] .avatar`
        )

        if (userAvatar) {
          const clonedAvatar = userAvatar.cloneNode(true)
          presence.appendChild(clonedAvatar)
          // Drawn by CSS, as the initial is: text in here would be part of the field's label
          presence.dataset.name = userAvatar.parentElement.dataset.presenceName || ''
          // Text: the label is the other user's display name
          tippy(clonedAvatar, { content: clonedAvatar.dataset.popover })
        }

        // Lock the field wrapper — sticky: the form re-renders on every
        // validate and a plain classList.add would be wiped by the patch
        const fieldWrapper = fieldPresence.closest('.field-wrapper')
        const shared = this.textEpoch && !fieldWrapper?.querySelector('.code-editor') &&
          fieldWrapper?.querySelector(`${TEXTS}, .tiptap-text`)
        if (fieldWrapper && !shared) {
          this.js().addClass(fieldWrapper, 'field-locked')
        }
      }
    })
  },

  // Removes the avatars matching `selector` (a tab's, or all of a user's)
  // from the entry fields they were in, and unlocks a field nobody else is
  // in.
  releaseField(selector) {
    document.querySelectorAll(`.field-presence-user${selector}`)
      .forEach(el => {
        const fieldWrapper = el.closest('.field-wrapper')
        el.remove()
        if (fieldWrapper && !fieldWrapper.querySelector('.field-presence-user')) {
          this.js().removeClass(fieldWrapper, 'field-locked')
        }
      })
  },

  markInput() {
    this.$form.brandoInputRevision++
  },

  collectionRefused(saving) {
    app.toast.notification('error', saving ? this.el.dataset.textUnavailable : this.el.dataset.collectionUnavailable)
  },

  textSession(epoch = this.el.dataset.textSession) {
    if (this.el.brandoSession && epoch === this.textEpoch) return
    const changed = this.textEpoch || epoch
    this.textEpoch = epoch
    this.el.brandoSession?.destroy()
    this.el.brandoSession = epoch === null ? null : textSession(this)
    if (changed) this.el.dispatchEvent(new Event('brando:text-session'))
  },

  updated() {
    if (this.el.brandoSession) this.textSession()
    this.el.brandoSession?.updated()
    this.tabs.updated()
    this.open.updated()
    this.draftRecovery?.updated()
    this.updateToolbarOffset()
    this.observeStuckToolbar()
    this.dirtyFields.apply()
    this.notes.apply()
  },

  destroyed() {
    this.textSession(null)
    this.el.removeEventListener('brando:save-entry', this.saveRequested)
    this.el.removeEventListener('click', this.beforeCollection, true)
    this.$form.removeEventListener('submit', this.beforeCollection, true)
    this.el.removeEventListener('input', this.trackInput, true)
    this.el.removeEventListener('change', this.trackInput, true)
    this.stopTrimming()
    this.tabs?.destroy()
    this.open?.destroy()
    this.follow?.destroy()
    this.presence?.destroy()
    this.el.removeEventListener('brando:visit-block', this.onVisitBlock)
    this.el.removeEventListener('brando:visit-field', this.onVisitField)
    this.el.removeEventListener('phx:push', this.onPush, true)
    delete this.$form.brandoDecorateField
    this.notes?.destroy()
    this.el.removeEventListener('mouseover', this.onBlockNameHover)
    if (app.notes === this.notes) app.notes = null
    this.stopLocatingBlock?.()
    this.toolbarObserver?.disconnect()
    this.stuckObserver?.disconnect()
    this.toolbarStyle?.remove()
    this.draftRecovery?.destroy()
    if (!this.skipKeydown) {
      window.removeEventListener('keydown', this.submitListenerEvent, false)
    }
  },

  // The entry toolbar is sticky. Once it sticks, content scrolls under the
  // gap between its tabs and its tools, so the bar takes a page-coloured band
  // (`is-stuck`, Form.css). The sentinel just above the bar crosses the bar's
  // sticky `top` exactly when the bar sticks. The class goes through
  // `this.js()` so LiveView patches keep it.
  observeStuckToolbar() {
    const sentinel = this.el.querySelector('.form-content > .form-tabs-sentinel')
    if (sentinel === this.$stuckSentinel) return
    this.stuckObserver?.disconnect()
    this.$stuckSentinel = sentinel
    const toolbar = sentinel?.nextElementSibling
    if (!toolbar?.classList.contains('form-tabs')) return
    const top = parseFloat(getComputedStyle(toolbar).top) || 0
    this.stuckObserver = new IntersectionObserver(([entry]) => {
      const bar = this.$stuckSentinel?.nextElementSibling
      if (!bar) return
      const line = entry.rootBounds ? entry.rootBounds.top : top + 1
      const stuck = !entry.isIntersecting && entry.boundingClientRect.top < line
      if (stuck === bar.classList.contains('is-stuck')) return
      if (stuck) this.js().addClass(bar, 'is-stuck')
      else this.js().removeClass(bar, 'is-stuck')
    }, { rootMargin: `-${top + 1}px 0px 0px 0px` })
    this.stuckObserver.observe(sentinel)
  },

  disconnected() {
    // The form says so at its top, and no more once it is back
    holdPlace()
    // No word comes of who leaves a field while the connection is lost. Its lock
    // stays until this form is back: whoever is still in it says so again then,
    // before or after `reconnected()`, and the others are gone.
    document.querySelectorAll('.field-presence-user').forEach(el => { el.dataset.unheard = '' })
    this.textSession(null)
    this.presence.disconnected()
    this.offline = true
    this.draftRecovery?.disconnected()
  },
  reconnected() {
    this.releaseField('[data-unheard]')
    this.textSession()
    this.offline = false
    this.draftRecovery?.reconnected()
  },

  // An input bound to a shared text sends its own updates, before or after the
  // event that says it changed. Hold the text by the update that carries it.
  trackBound(target, type, typed) {
    if (type !== 'input') return
    this.markInput()
    const hold = () => {
      typed(target)
      const number = target.brandoText?.pushed
      if (number) this.draftRecovery?.sent(target, number)
    }
    if (target.brandoText.pushed) hold()
    else queueMicrotask(hold)
  },

  // ⇧⌘S saves and closes, ⌘S saves and stays. Ctrl stands in for ⌘ off a
  // Mac, and the key is compared in lower case so Caps Lock doesn't matter.
  // ⌘S saves and stays, ⇧⌘S saves and closes (`save` and `save-close` in
  // the shortcut registry, which the shortcut sheet lists).
  submitListener(ev) {
    if (!matches('save', ev) && !matches('save-close', ev)) return
    ev.preventDefault()

    // The entry form saves without a form submit, which would take the focus
    // from what is being typed in, and says in the same push whether to stay
    // (`saveForm.js`).
    if (this.$form.dataset.saveEvent) {
      saveForm(this, this.$form, { stay: !ev.shiftKey })
      return
    }

    const submit = () => saveForm(this, this.$form)

    if (ev.shiftKey) {
      submit()
    } else {
      // Submit once the server has taken the target, not after a guessed delay.
      this.pushEventTo(this.el, 'save_redirect_target', { save_redirect_target: 'self' }, submit)
    }
  },
})
