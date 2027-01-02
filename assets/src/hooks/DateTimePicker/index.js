import { Dom } from '@brandocms/jupiter'
import Flatpickr from 'flatpickr'
import { Norwegian } from 'flatpickr/dist/l10n/no.js'
import { draw, write } from '../../Presence/drawn'
import { unheard } from '../../Presence/unstored'

const LOCALES = {
  no: Norwegian
}

// A date alone, as the date picker writes it (`2026-12-01`): a field that
// was a date before it became a date and time still holds one
const DATE_ONLY = /^(\d{4})-(\d{2})-(\d{2})$/

// Flatpickr reads a date alone as midnight UTC, the day before west of
// Greenwich; the picker shows it as that day at midnight where the editor is
const parseValue = value => {
  const match = DATE_ONLY.exec(value)
  return match ? new Date(match[1], match[2] - 1, match[3]) : value
}

export default app => ({
  mounted() {
    this.locale = this.el.dataset.locale
    this.serverValue = this.el.dataset.value
    this.isGlobal = !!this.el.closest('form[id^="global-set-form-"]')
    this.initialize()
    this.el.addEventListener('brando:heard', ({ detail }) => this.updated(detail.instead))
  },

  // `instead`: what its editor chose isn't there, also where that is what it showed before
  updated(instead) {
    // The named input lives inside the ignored Flatpickr subtree, so
    // LiveView never renames it. A subform row's inputs are named by
    // position, which changes when a row above it is removed; keep the name
    // current, or the next change sends this value as a stray row (#3157).
    const name = this.el.dataset.name
    if (name && this.$targetEl.name !== name) this.$targetEl.name = name

    // Until the server has answered a page that is back, it shows what its editor chose
    if (unheard(this.$targetEl)) return

    const value = this.el.dataset.value
    if (value === this.serverValue && !instead) {
      if (this.el.dataset.stored !== this.stored) this.drawn()
      return
    }

    this.serverValue = value
    this.keepStoredValue(value)
    // The named input lives inside the ignored Flatpickr subtree. Applying a
    // server value must update both controls without emitting another edit.
    if (value) {
      this.flatpickrInstance.setDate(parseValue(value), false)
    } else {
      this.flatpickrInstance.clear(false)
    }
    this.drawn()
  },

  // Flatpickr writes the named input itself, in its own way, and shows a default there
  // that the server doesn't have
  drawn() {
    this.stored = this.el.dataset.stored
    draw(this.$targetEl, this.$targetEl.value, this.stored)
  },

  // Showing a value must not change it: flatpickr writes the date and time it
  // shows into the named input when it reads the value, when its calendar
  // closes and when a time field loses focus, where the next change in the
  // form would save it. A field stored as text (`data-keep-date`) keeps a date
  // alone for as long as the picker shows that day at midnight, whichever of
  // those wrote it; any other date and time is written in full. A typed field
  // always takes the date and time, which is what it casts.
  keepStoredValue(value) {
    // Globals also hold datetimes without an offset. Flatpickr reads them
    // in the editor's time zone. Keep the text until that local time changes.
    const keep = this.isGlobal || (this.el.dataset.keepDate !== undefined && DATE_ONLY.test(value))
    this.keptDate = keep && value ? { value, time: this.comparisonTime(parseValue(value)) } : null
  },

  // Globals show only local minutes. Flatpickr drops milliseconds on mount
  // and seconds when it reads the displayed text on close.
  comparisonTime(value) {
    const date = new Date(value)
    return this.isGlobal ? date.setSeconds(0, 0) : date.getTime()
  },

  // Flatpickr formats every value it writes or shows through here: the
  // named input's (`Z`), the visible input's and the calendar's labels
  formatDate(date, format, locale) {
    const kept = this.keptDate
    if (kept && format === 'Z' && this.comparisonTime(date) === kept.time) return kept.value
    return Flatpickr.formatDate(date, format, locale)
  },

  destroyed() {
    this.$btnClear?.removeEventListener('click', this.clearDate)
    this.flatpickrInstance?.destroy()
  },

  initialize() {
    let opts = {
      enableTime: true,
      minuteIncrement: 15,
      time_24hr: true,
      altInput: true,
      // Compact so two fit side by side, matching the date picker's d/m/y; the
      // short weekday stays, it is what shows a date fell on the wrong day.
      // A caller can still ask for its own (`alt_format:` on the input)
      altFormat: this.el.dataset.altFormat || 'D d/m/y @ H:i',
      dateFormat: 'Z',
      defaultDate: parseValue(this.serverValue),
      allowInput: true,
      formatDate: (date, format, locale) => this.formatDate(date, format, locale),
      onChange: () => write(this.$targetEl),
      // On a phone flatpickr hands over to the browser's own picker and
      // formats the value without `formatDate`. Fields that need to keep
      // the original text use Flatpickr's calendar there too.
      disableMobile: this.isGlobal || this.el.dataset.keepDate !== undefined
    }

    if (this.locale !== 'en') {
      opts = { ...opts, locale: LOCALES[this.locale] }
    }

    this.timezone = Intl.DateTimeFormat().resolvedOptions().timeZone
    this.$timezoneEl = Dom.find(this.el, '.timezone [data-timezone]')
    this.$btnClear = Dom.find(this.el, 'button.clear-datetime')
    this.$targetEl = Dom.find(this.el, '.flatpickr')
    this.keepStoredValue(this.serverValue)
    this.flatpickrInstance = Flatpickr(this.$targetEl, opts)
    this.drawn()

    this.$timezoneEl.textContent = this.timezone

    this.clearDate = () => this.flatpickrInstance.clear()
    this.$btnClear.addEventListener('click', this.clearDate)
  }
})
