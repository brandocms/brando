import bindPickerGrid from '../shared/pickerGrid'

export default app => ({
  mounted() {
    this.grid = bindPickerGrid(this, 'image', {
      // The organize bar sits outside the grid and can be replaced by a patch.
      dragRoot: document,
      fromBar: target => {
        const bar = document.getElementById(this.el.dataset.thumbsId)?.closest('.image-picker-organize-bar')
        return bar && target.closest('.image-picker-organize-bar') === bar
      },
      renderThumbs: (rows, organized) => this.renderOrganizeThumbs(rows, organized),
    })
    this.handleEvent('image_picker_selection_changed', this.grid.updateSelection)

    // A pick from the whole library: the server answers with the image made
    // for the field (the picked one, or its copy cut to the field's sizes),
    // and the field takes it through its own `select_image`.
    this.handleEvent('b:image_picker:pick', ({ id, target, values }) => {
      // The field the image was picked for, which the server names, with
      // what its opener said the pick is for
      if (target) this.pushEventTo(target, 'select_image', { ...(values || {}), id: String(id) })
    })
  },

  // Show the selection even when its rows are scrolled out of view.
  renderOrganizeThumbs(rows, organized) {
    const container = document.getElementById(this.el.dataset.thumbsId)
    if (!container) return

    const max = 8
    const selected = Array.from(rows).filter(row => organized.has(row.dataset.id))

    container.replaceChildren(
      ...selected.slice(0, max).map(row => {
        const source = row.querySelector('img')
        const thumb = document.createElement('img')
        thumb.src = source ? source.currentSrc || source.src : ''
        thumb.alt = ''
        return thumb
      })
    )

    if (organized.size > max) {
      const more = document.createElement('span')
      more.textContent = `+${organized.size - max}`
      container.append(more)
    }
  },

  destroyed() {
    this.grid.unbind()
  }
})
