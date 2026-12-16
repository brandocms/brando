import { compare, visible } from './inspect'

const sizes = { desktop: [1440, 900], tablet: [768, 1024], mobile: [375, 812] }

export const ImpactPages = {
  mounted() {
    this.handleEvent('impact:open', ({ index }) => {
      const row = this.el.querySelector('#impact-page-' + index + ' .impact-row')
      row?.focus({ preventScroll: true })
      row?.scrollIntoView({ block: 'center' })
    })
  }
}

const sourceOf = node => node?.closest('[data-impact-source]')?.dataset.impactSource

export default () => ({
  mounted() {
    this.find = selector => this.el.querySelector(selector)
    this.canvas = this.find('.visual-canvas')
    this.stage = this.find('.visual-stage')
    this.before = this.find('[data-side="before"] iframe')
    this.after = this.find('[data-side="after"] iframe')
    this.frames = [this.before, this.after].filter(Boolean)
    this.device = 'desktop'
    this.accent = getComputedStyle(this.el).getPropertyValue('--brando-accent')
    this.controller = new AbortController()
    const options = { signal: this.controller.signal }
    this.el.addEventListener('click', event => this.click(event), options)
    this.find('input[type=range]')?.addEventListener('input', event => {
      this.el.style.setProperty('--split', event.target.value + '%')
    }, options)
    this.find('[data-highlights]').addEventListener('change', () => this.highlight(), options)
    this.observer = new ResizeObserver(() => this.resize())
    this.observer.observe(this.canvas)
    window.addEventListener('resize', () => this.resize(), options)
    this.resize()

    for (const frame of this.frames) {
      frame.addEventListener('load', () => this.ready(frame), options)
      if (frame.contentDocument?.URL === 'about:srcdoc' && frame.contentDocument.readyState === 'complete') {
        this.ready(frame)
      }
    }
  },

  destroyed() {
    this.controller.abort()
    this.observer.disconnect()
    cancelAnimationFrame(this.measurement)
  },

  async ready(frame) {
    const doc = frame.contentDocument
    if (!doc?.body || doc.URL !== 'about:srcdoc') {
      this.find('[data-summary]').textContent = this.el.dataset.failed
      return
    }
    const options = { signal: this.controller.signal }
    await doc.fonts.ready
    if (options.signal.aborted || frame.contentDocument !== doc) return

    doc.defaultView.addEventListener('resize', () => this.measure(), options)
    // A responsive source can finish loading after the resize measurement.
    // Image events don't bubble, so listen on the document in capture phase.
    const imageSettled = event => {
      if (event.target.localName === 'img') this.measure()
    }
    doc.addEventListener('load', imageSettled, { ...options, capture: true })
    doc.addEventListener('error', imageSettled, { ...options, capture: true })
    doc.addEventListener('scroll', () => this.sync(frame), options)
    const locate = event => this.block(sourceOf(event.target))
    doc.addEventListener('pointerover', locate, options)
    doc.addEventListener('click', event => {
      event.preventDefault()
      locate(event)
    }, options)
    frame.dataset.ready = 'true'
    if (this.frames.every(item => item.dataset.ready)) this.measure()
  },

  resize() {
    // The Content tab hides the canvas while keeping both frames mounted.
    if (!this.canvas.clientWidth) return
    const [width, height] = sizes[this.device]
    const pair = this.el.dataset.mode === 'pair'
    const available = pair ? (this.canvas.clientWidth - 12) / 2 : this.canvas.clientWidth
    const scale = Math.min(available / width, 1, Math.max(400, window.innerHeight * 0.69) / height)
    this.stage.style.setProperty('--view-width', width * scale + 'px')
    this.stage.style.height = height * scale + 'px'
    for (const frame of this.frames) {
      frame.style.width = width + 'px'
      frame.style.height = height + 'px'
      frame.style.transform = 'scale(' + scale + ')'
    }
    this.find('.visual-size').textContent = width + ' × ' + height
  },

  sync(frame) {
    const target = frame === this.before ? this.after : this.before
    if (!target || !target.dataset.ready) return
    const from = frame.contentDocument.scrollingElement
    const to = target.contentDocument.scrollingElement
    if (from.scrollTop === frame.syncedTop) return
    const ratio = from.scrollTop / Math.max(1, from.scrollHeight - from.clientHeight)
    to.scrollTop = ratio * Math.max(0, to.scrollHeight - to.clientHeight)
    target.syncedTop = to.scrollTop
    frame.syncedTop = null
  },

  setTab(type, value) {
    this.el.querySelectorAll('button[data-' + type + ']').forEach(button => {
      button.setAttribute('aria-pressed', String(button.dataset[type] === value))
    })
    this.el.dataset[type] = value
    this.resize()
  },

  click(event) {
    const button = event.target.closest('button')
    if (!button) return
    const { device, mode, step, issue } = button.dataset
    if (mode) this.setTab('mode', mode)
    if (device) {
      this.device = device
      this.setTab('device', device)
    }
    if (step && this.changes?.length) {
      const count = this.changes.length
      this.index = this.index === -1 && step === '-1' ? count - 1 : (this.index + Number(step) + count) % count
      this.jump(this.changes[this.index])
    }
    if (issue !== undefined) this.jump(this.findings[Number(issue)].section, { revealAfter: true })
    if (button.hasAttribute('data-locate')) {
      const uid = button.closest('[data-source]').dataset.source
      const node = this.nodes?.get(uid)
      if (node) this.jump({ after: node })
    }
  },

  measure() {
    cancelAnimationFrame(this.measurement)
    this.measurement = requestAnimationFrame(() => {
      if (!this.frames.every(item => item.dataset.ready)) return
      this.clear()
      // A late image can insert a change before the one being inspected.
      const selected = this.selected?.after || this.selected?.before
      const { changes, findings } = compare(this.before, this.after)
      const mode = this.el.dataset.mode
      const single = mode === 'before' || mode === 'after'
      this.index = changes.findIndex(change =>
        (change.after || change.before) === selected && (!single || visible(change[mode]))
      )
      this.selected = changes[this.index]
      this.sources(changes)
      this.changes = changes
      this.findings = findings
      this.el.querySelectorAll('[data-step]').forEach(button => { button.disabled = !changes.length })
      const issues = this.find('.visual-issues')
      issues.replaceChildren()
      this.find('[data-summary]').textContent = findings.length ? '' : this.el.dataset.empty
      findings.forEach(({ name, kind }, index) => {
        const button = document.createElement('button')
        button.type = 'button'
        button.className = 'btn btn--sm'
        button.dataset.issue = index
        button.textContent = this.el.dataset[kind] + ' · ' + name.slice(0, 76)
        issues.append(button)
      })
      this.highlight()
    })
  },

  sources(changes) {
    const labels = new Map()
    for (const { after, kinds } of changes) {
      const uid = sourceOf(after)
      if (!uid) continue
      if (!labels.has(uid)) labels.set(uid, new Set())
      for (const kind of kinds) labels.get(uid).add(this.el.dataset[kind])
    }

    this.nodes = new Map()
    for (const node of this.after?.contentDocument.querySelectorAll('[data-impact-source]') || []) {
      if (visible(node)) this.nodes.set(node.dataset.impactSource, node)
    }
    for (const row of this.el.querySelectorAll('[data-source]')) {
      const uid = row.dataset.source
      row.querySelector('[data-locate]').disabled = !this.nodes.has(uid)
      row.querySelector('[data-kinds]').textContent = Array.from(labels.get(uid) || []).join(' · ')
    }
  },

  clear() {
    for (const [node, outline] of this.outlines || []) node.style.outline = outline
    this.outlines = new Map()
  },

  highlight() {
    this.clear()
    if (!this.changes) return
    this.find('[data-position]').textContent = this.index < 0
      ? this.el.dataset.changes + ' · ' + this.changes.length
      : (this.index + 1) + ' / ' + this.changes.length
    const all = this.find('[data-highlights]').checked ? this.changes : []
    for (const section of [...all, this.selected].filter(Boolean)) {
      for (const node of [section.before, section.after].filter(Boolean)) {
        if (!this.outlines.has(node)) this.outlines.set(node, node.style.outline)
        node.style.outline = (section === this.selected ? '4px solid ' : '2px dashed ') + this.accent
      }
    }
  },

  block(uid) {
    if (this.activeBlock === uid) return
    this.activeBlock = uid
    for (const row of this.el.querySelectorAll('[data-source]')) {
      row.classList.toggle('is-current', row.dataset.source === uid)
    }
  },

  jump(section, { revealAfter = false } = {}) {
    const { before, after } = section
    const hasBefore = visible(before)
    const hasAfter = visible(after)
    if (!hasBefore && !hasAfter) return
    this.selected = section
    if (!hasAfter) this.setTab('mode', 'before')
    else if (!hasBefore || (revealAfter && this.el.dataset.mode === 'before')) this.setTab('mode', 'after')
    const target = hasAfter ? after : before
    this.block(sourceOf(after))
    this.highlight()
    this.stage.scrollIntoView({ block: 'nearest' })
    const doc = target.ownerDocument
    const frame = doc.defaultView.frameElement
    frame.syncedTop = null
    doc.scrollingElement.scrollTop += target.getBoundingClientRect().top - doc.documentElement.clientHeight / 3
    this.sync(frame)
  }
})
