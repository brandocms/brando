import { Dom } from '@brandocms/jupiter'
import Picker from 'vanilla-picker/csp'
import { draw, write } from '../../Presence/drawn'
import { unheard } from '../../Presence/unstored'
import pendingChange, { FLUSH_EVENT } from '../Form/pendingChange'
import { positionDropdown } from '../../floatingDropdowns'

export default app => ({
  mounted() {
    this.picker = null
    // Until the server has answered a page that is back, it shows what its editor chose
    const chosen = () => unheard(Dom.find(this.el.dataset.input))
    Dom.find(this.el.dataset.input).addEventListener('brando:heard', ({ detail }) => {
      if (detail.instead) this.setColor(this.el.dataset.color)
    })

    const observer = new MutationObserver(mutations => {
      mutations.forEach(mutation => {
        if (mutation.type === 'attributes' && mutation.attributeName === 'data-color' && !chosen()) {
          this.setColor(this.el.dataset.color)
        }

        if (mutation.type === 'attributes' && mutation.attributeName === 'data-stored' && !chosen()) this.drawn()

        if (mutation.type === 'attributes' && mutation.attributeName === 'data-opacity') {
          this.initialize()
          return
        }

        if (mutation.type === 'attributes' && mutation.attributeName === 'data-palette') {
          this.initialize()
          return
        }
      })
    })

    observer.observe(this.el, { attributes: true })
    this.initialize()

    // A save asks for the colour picked in the last moments
    // (`Form/pendingChange.js`).
    this.onFlush = event => {
      if (event.detail?.root && !event.detail.root.contains(this.el)) return
      this.change?.flush()
    }
    document.addEventListener(FLUSH_EVENT, this.onFlush)
  },

  // It can show a default that the server doesn't have
  drawn() {
    const input = Dom.find(this.el.dataset.input)
    draw(input, input.value, this.el.dataset.stored)
  },

  destroyed() {
    document.removeEventListener(FLUSH_EVENT, this.onFlush)
    this.change?.cancel()
    this.position?.stop()
    this.picker?.destroy()
  },

  initialize() {
    if (this.picker) {
      this.change?.flush()
      this.position?.stop()
      this.picker.destroy()
      this.picker = null
    }

    const initialColor = this.el.dataset.color
    const opacity = this.el.hasAttribute('data-opacity')
    const inputTarget = Dom.find(this.el.dataset.input)
    this.drawn()
    const isGlobal = inputTarget.form?.id.startsWith('global-set-form-')
    const paletteColors = this.el.hasAttribute('data-palette')
      ? this.el.dataset.palette.split(',')
      : []

    this.circle = this.el.querySelector('.circle')
    this.colorHex = this.el.querySelector('.color-hex')
    this.clearColorBtn = this.el.querySelector('.clear-color')

    this.clearColorBtn.addEventListener('click', e => {
      e.preventDefault()
      e.stopPropagation()
      if (isGlobal) this.change.cancel()
      this.setColor(null)
      write(inputTarget, '')
      inputTarget.dispatchEvent(new Event('input', { bubbles: true }))
    })

    this.setColor(initialColor)

    const parent = this.el.querySelector('.picker-target')
    const notify = () => inputTarget.dispatchEvent(new Event('input', { bubbles: true }))
    const pick = color => {
      let processedColor = color.printHex(opacity)
      if (processedColor.length === 9 && processedColor.slice(-2) === 'ff') {
        processedColor = processedColor.slice(0, -2)
      }

      // Ignore repeats of the current pick
      if (inputTarget.value.toLowerCase() === processedColor) return

      this.setColor(processedColor)
      write(inputTarget, processedColor)

      if (isGlobal) this.change()
      else notify()
    }

    // On Globals, expose the pick against data-color immediately so a
    // remote patch can keep its starting value. Only delay the event.
    this.change = pendingChange(isGlobal ? notify : pick, 100)

    // Painted in the browser's top layer, where no table's frame or scrolling
    // panel can cut it off
    const float = picker => {
      const popup = picker.domElement
      popup.popover = 'manual'
      popup.showPopover()
      this.position = positionDropdown(parent, popup, {
        placement: 'bottom-start',
        overlap: true,
        // A phone's keyboard can cover the swatch, of a picker being typed in
        onHidden: () => document.activeElement === picker._domEdit || picker.closeHandler()
      })
    }

    this.picker = new Picker({
      parent: parent,
      popup: 'bottom',
      alpha: opacity,
      onChange: isGlobal ? pick : this.change,

      onOpen: function () {
        this._colorToSplotch = {}
        this._domPalette = this.domElement.querySelectorAll('.picker_palette')[0]
        this._domPalette.innerHTML = ''
        this._colorToSplotch = {}
        for (let i = 0; i < paletteColors.length; i += 1) {
          const splotch = document.createElement('div')
          splotch.classList.add('picker_splotch')
          const c = new this.color.constructor(paletteColors[i])
          this._colorToSplotch[c.hslaString] = splotch
          splotch.addEventListener(
            'click',
            function (c, e) {
              this._setColor(c.hslaString)
            }.bind(this, c)
          )
          splotch.style.backgroundColor = c.hslaString
          this._domPalette.appendChild(splotch)
        }
        float(this)
      },

      onClose: () => {
        this.position?.stop()
        this.picker.domElement.hidePopover()
      },

      template: `
      <div class="picker_wrapper" tabindex="-1">
        <div class="picker_hue picker_slider">
          <div class="picker_selector"></div>
        </div>
        <div class="picker_sl">
          <div class="picker_selector"></div>
        </div>
        <div class="picker_alpha picker_slider">
          <div class="picker_selector"></div>
        </div>
        <div class="picker_palette"></div>
        <div class="picker_editor">
          <input aria-label="Type a color name or hex value"/>
        </div>
        <div class="picker_sample"></div>
        <div class="picker_done">
          <button>Ok</button>
        </div>
        <div class="picker_cancel">
          <button>Cancel</button>
        </div>
      </div>
      `
    })
    // Given a colour, or opened without one, the picker reports it as a pick.
    // It is nobody's, and would be saved as this editor's.
    this.picker.setColor(initialColor || '#0cf', true)
  },

  setColor(color) {
    this.circle.style.background = color
    this.colorHex.textContent = color || '(no color)'
  }
})
