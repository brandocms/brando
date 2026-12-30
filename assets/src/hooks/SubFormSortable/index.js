import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'

export default app => ({
  mounted() {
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

  getOrder() {
    return []
  },

  setOrder(sortable) {
    // Rows are named by their keys (`SubformHelpers.row_key/1`), not their
    // positions, which move under a drag that crosses another change.
    this.pushEventTo(this.el, 'sequenced_subform', { ids: sortable.toArray() })
  }
})
