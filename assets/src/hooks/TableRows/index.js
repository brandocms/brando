// The rows of an inline subform, a table block or a variable list: a row that is added,
// by a colleague too, opens over 350ms, making space as its contents appear. Each row has
// an element of its own, by its ID.
// The Web Animations API leaves no inline style for a patch to strip.
import revealRow from '../../rowMotion'

const ROWS = '.subform-entry, .table-row'

export default () => ({
  mounted() {
    this.drawn = new Set(this.rows())

    this.onRemove = event => {
      if (event.target.closest('[phx-hook="Brando.TableRows"]') !== this.el) return
      const row = event.target.closest(this.el.dataset.rowSelector || ROWS)
      const animation = row && revealRow(row, true)
      if (!animation) { event.detail.done?.(); return }
      const button = event.target
      // The exiting row still has its inputs until the patch lands. Include
      // the same drop parameter in any Save/change serialized meanwhile, so
      // those old inputs cannot restore the row. Ordinary FormData omits the
      // clicked button itself. The temporary input goes with the next patch.
      let drop
      if (button.name) {
        drop = document.createElement('input')
        drop.type = 'hidden'
        drop.name = button.name
        drop.value = button.value
        if (button.hasAttribute('form')) drop.setAttribute('form', button.getAttribute('form'))
        row.append(drop)
      }
      this.removing = { row, animation, drop }
      // Push the existing change immediately; only its DOM patch, which takes the row
      // out, waits for the exit. Keep the collapsed effect until that patch arrives.
      animation.finished.catch(() => {}).finally(() => event.detail.done?.())
      this.removeTimer = setTimeout(() => this.finishRemove(), 5000)
    }
    this.el.addEventListener('b:row-remove', this.onRemove)

    this.onClick = (event) => {
      if (this.removing) {
        event.preventDefault()
        event.stopPropagation()
        return
      }
      const remove = event.target.closest('.subform-delete, .identifier-remove button')
      if (remove && remove.closest('[phx-hook="Brando.TableRows"]') === this.el) {
        this.liveSocket.execJS(remove, JSON.stringify([
          ['dispatch', { event: 'b:row-remove', blocking: true }],
        ]))
      }
    }

    this.observer = new MutationObserver(() => {
      this.syncNames()
      this.reveal()
    })
    this.observer.observe(this.el, { childList: true, subtree: true, attributes: true, attributeFilter: ['name'] })
    this.el.addEventListener('click', this.onClick)
  },

  updated() {
    this.syncNames()
    // A row can be in another place, or have been stored (`Notes`)
    this.el.dispatchEvent(new CustomEvent('brando:rows-drawn', { bubbles: true }))
  },

  // A row has an ID of its own, but its inputs are named by its position.
  // A removal can patch the hidden identity while a pending change still
  // locks an input under the old position. Match names to the rendered row,
  // leaving values, focus and LiveView's locks alone. Observe descendant
  // patches too: unlocking an input need not update this hook's element.
  syncNames() {
    for (const row of this.el.querySelectorAll(ROWS)) {
      const identity = row.querySelector(':scope > input[name$="[_persistent_id]"]')
      if (!identity) continue
      const name = identity.name.slice(0, -'[_persistent_id]'.length)
      const position = name.match(/^(.*)\[\d+\]$/)
      if (!position) continue
      const prefix = position[1].replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
      const previous = new RegExp(`^${prefix}\\[\\d+\\](?=\\[)`)
      for (const input of row.querySelectorAll('input[name], textarea[name], select[name], button[name]')) {
        const next = input.name.replace(previous, () => name)
        if (input.name !== next) input.name = next
      }
    }
  },

  destroyed() {
    this.observer.disconnect()
    this.el.removeEventListener('click', this.onClick)
    this.el.removeEventListener('b:row-remove', this.onRemove)
    this.finishRemove(false)
  },

  finishRemove(settleHover = true) {
    clearTimeout(this.removeTimer)
    cancelAnimationFrame(this.settleFrame)
    // The next row comes under a pointer that is still, and has the hover as this one is
    // gone: its background and tools don't fade in from zero for that.
    if (this.removing && settleHover && this.el.isConnected) {
      this.el.dataset.rowsSettling = ''
      this.settleFrame = requestAnimationFrame(() => {
        this.settleFrame = requestAnimationFrame(() => delete this.el.dataset.rowsSettling)
      })
    } else {
      delete this.el.dataset.rowsSettling
    }
    this.removing?.animation.cancel()
    this.removing?.drop?.remove()
    this.removing = null
  },

  // But for the copy of one that follows the pointer in a drag
  rows() {
    return [...this.el.querySelectorAll(`:is(${this.el.dataset.rowSelector || ROWS}):not(.sortable-fallback)`)]
      .filter(row => row.parentElement.closest('[phx-hook="Brando.TableRows"]') === this.el)
  },

  reveal() {
    if (this.removing && !this.removing.row.isConnected) this.finishRemove()
    const rows = this.rows()
    rows.filter(row => !this.drawn.has(row)).forEach(row => revealRow(row))
    this.drawn = new Set(rows)
  }
})
