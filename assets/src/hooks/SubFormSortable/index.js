import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'

export default app => ({
  mounted() {
    this.awaitValidation = false
    this.embeds = this.el.dataset.embeds

    this.sortable = new Sortable(this.el, {
      animation: 350,
      ghostClass: 'is-sorting',
      swapThreshold: 0.5,
      handle: '.subform-handle',
      draggable: '.subform-entry',
      store: {
        get: this.getOrder.bind(this),
        set: this.setOrder.bind(this)
      }
    })
  },

  destroyed() {
    destroySortable(this.sortable)
  },

  updated() {
    if (this.awaitValidation) {
      this.pushEventTo(this.el, 'force_validate')
      this.awaitValidation = false
    }
  },

  getOrder() {
    return []
  },

  setOrder(sortable) {
    // Rows are named by their keys (`SubformHelpers.row_key/1`), not their
    // positions, which move under a drag that crosses another change.
    const sortedArray = sortable.toArray()
    if (this.embeds) {
      this.pushEventTo(
        this.el,
        'sequenced_subform',
        { ids: sortedArray, embeds: this.embeds },
        () => {
          this.awaitValidation = true
        }
      )
    } else {
      this.pushEventTo(this.el, 'sequenced_subform', { ids: sortedArray, embeds: this.embeds })
    }
  }
})
