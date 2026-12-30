import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'
import { detachFallback } from '../shared/sortableFallback'
import { rememberOrder, sorted } from '../shared/sorted'

export default (app) => ({
  mounted() {
    this.sortable = new Sortable(this.el, {
      group: this.el.dataset.sortableId,
      animation: 150,
      dragClass: 'drag-item',
      draggable: this.el.dataset.sortableSelector || '.draggable',
      ghostClass: 'is-sorting',
      handle: this.el.dataset.sortableHandle,
      swapThreshold: 0.5,
      forceFallback: true,
      onStart: (e) => {
        detachFallback(e.item)
        rememberOrder(this.el)
      },
      onEnd: (e) => {
        // A row dropped where it stood changed nothing. Sending it would put
        // this browser's list over one another editor has changed meanwhile.
        if (e.from === e.to && e.oldIndex === e.newIndex) return

        // A row without a sort input changes the form as a whole.
        if (!sorted(e.item, this.el)) {
          this.el.closest('form')?.querySelector('input')?.dispatchEvent(new Event('input', { bubbles: true }))
        }

        let params = {
          old: e.oldIndex,
          new: e.newIndex,
          to: e.to.dataset,
          ...e.item.dataset,
        }
        this.pushEventTo(
          this.el,
          this.el.dataset['drop'] || 'reposition',
          params
        )
      },
    })
  },

  destroyed() {
    destroySortable(this.sortable)
  },
})
