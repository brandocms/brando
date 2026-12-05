import Sortable from 'sortablejs'
import { detachFallback } from '../shared/sortableFallback'

export default (app) => ({
  mounted() {
    this.target = this.el.dataset.target
    this.sortableSelector = this.el.dataset.sortableSelector
    this.handle = this.el.dataset.sortableHandle
    this.sortableId = this.el.dataset.sortableId
    this.sortableParams = this.el.dataset.sortableParams
    this.sortableBinaryKeys = this.el.dataset.sortableBinaryKeys
    this.sortableDispatchEvent = this.el.dataset.sortableDispatchEvent
    this.sortableDispatchEventTargetId =
      this.el.dataset.sortableDispatchEventTargetId
    this.sortablePushEvent = this.el.dataset.sortablePushEvent
    this.sortableFilter =
      this.el.dataset.sortableFilter || '[data-sortable-filter]'

    let sorter = new Sortable(this.el, {
      group: this.sortableId,
      animation: 150,
      dragClass: 'drag-item',
      draggable: this.sortableSelector || '.draggable',
      ghostClass: 'is-sorting',
      handle: this.handle,
      // Nothing is sorted in a synchronized translation: its order follows
      // the source, and the server refuses a new one.
      filter: (evt) =>
        !!this.el.closest('.is-source-locked') ||
        !!evt.target.closest(this.sortableFilter),
      preventOnFilter: false,
      swapThreshold: 0.5,
      forceFallback: true,
      onStart: (e) => detachFallback(e.item),
      onEnd: (e) => {
        if (this.sortableDispatchEvent) {
          let target
          if (this.sortableDispatchEventTargetId) {
            // TODO: set debounce to 0, then back again after dispatching event
            target = document.getElementById(this.sortableDispatchEventTargetId)
          } else {
            target = this.el.closest('form').querySelector('input')
          }
          target.dispatchEvent(new Event('input', { bubbles: true }))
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
})
