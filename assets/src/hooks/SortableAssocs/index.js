import Sortable from 'sortablejs'
import { destroySortable } from '../shared/destroySortable'
import { inInnerList } from '../shared/innerList'
import { detachFallback } from '../shared/sortableFallback'
import { rememberOrder, sorted } from '../shared/sorted'

export default (app) => ({
  mounted() {
    this.sortableSelector = this.el.dataset.sortableSelector
    this.sortableDispatchEvent = this.el.dataset.sortableDispatchEvent
    this.sortablePushEvent = this.el.dataset.sortablePushEvent
    this.sortableFilter =
      this.el.dataset.sortableFilter || '[data-sortable-filter]'

    this.sortable = new Sortable(this.el, {
      group: this.el.dataset.sortableId,
      animation: 150,
      dragClass: 'drag-item',
      draggable: this.sortableSelector || '.draggable',
      ghostClass: 'is-sorting',
      handle: this.el.dataset.sortableHandle,
      // Nothing is sorted in a synchronized translation: its order follows
      // the source, and the server refuses a new one.
      filter: (evt) =>
        !!this.el.closest('.is-source-locked') ||
        inInnerList(this.el, evt.target) ||
        !!evt.target.closest(this.sortableFilter),
      preventOnFilter: false,
      swapThreshold: 0.5,
      forceFallback: true,
      onStart: (e) => {
        detachFallback(e.item)
        rememberOrder(this.el)
      },
      onEnd: (e) => {
        // A row dropped where it stood changed nothing. Sending it would put this
        // browser's order over one that another editor has given the list meanwhile.
        if (e.from === e.to && e.oldIndex === e.newIndex) return

        // A row without a sort input changes the form as a whole.
        if (this.sortableDispatchEvent && !sorted(e.item, this.el)) {
          this.el.closest('form').querySelector('input').dispatchEvent(new Event('input', { bubbles: true }))
        }

        if (this.sortablePushEvent) {
          // `order` is the complete new sequence, read from each item's
          // data-{orderKey}. Sortable's indices count every child of the list,
          // including hidden inputs rendered between the items.
          const orderKey = this.el.dataset.sortableOrderKey || 'id'
          const selector = this.sortableSelector || '.draggable'
          let params = {
            old: e.oldIndex,
            new: e.newIndex,
            to: e.to.dataset,
            ...e.item.dataset,
            order: Array.from(this.el.children)
              .filter((el) => el.matches(selector))
              .map((el) => el.dataset[orderKey]),
          }

          const eventName = this.el.dataset['drop'] || 'reposition'
          const target = this.el.getAttribute('phx-target')

          if (target === 'live_view') {
            this.pushEvent(eventName, params)
          } else {
            this.pushEventTo(this.el, eventName, params)
          }
        }
      },
    })
  },

  destroyed() {
    destroySortable(this.sortable)
  },
})
