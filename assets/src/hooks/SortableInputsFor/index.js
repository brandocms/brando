import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'
import { detachFallback } from '../shared/sortableFallback'
import { sorted } from '../shared/sorted'

export default app => ({
  mounted() {
    this.sortable = new Sortable(this.el, {
      group: this.el.dataset.sortableId,
      animation: 150,
      dragClass: 'drag-item',
      draggable: this.el.dataset.sortableSelector,
      ghostClass: 'is-sorting',
      handle: this.el.dataset.sortableHandle,
      swapThreshold: 0.5,
      forceFallback: true,
      onStart: (e) => detachFallback(e.item),
      onEnd: (e) => {
        if (e.oldIndex === e.newIndex) return
        sorted(e.item, this.el)
      },
    })
  },

  destroyed() {
    destroySortable(this.sortable)
  }
})
