import { positionDropdown, promoteDropdown } from '../../floatingDropdowns'

// PreviewChooser mounts the menu only while open.
export default app => ({
  mounted() {
    const trigger = this.el.previousElementSibling
    promoteDropdown(this.el, this.js())
    this.position = positionDropdown(trigger, this.el, {
      onHidden: () => {
        if (this.closing) return
        this.closing = true
        app.liveSocket.execJS(this.el, this.el.dataset.dropdownClose)
      },
    })
  },
  updated() {
    this.position.update()
  },
  destroyed() {
    this.position.stop()
  },
})
