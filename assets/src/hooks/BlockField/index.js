import { renumberFootnotes } from '../../components/TipTap/extensions/Footnote'
import { beside } from '../PushSource'

export default app => ({
  mounted() {
    // An upload handed to a block made for a dropped file has settled
    // (`MediaDrop`): the field keeps the pending drops, so this reaches it
    // wherever the block has moved since
    this.onHandedUploadSettled = (event) => {
      const { uid, token, failed, error, unavailable, aborted } = event.detail
      beside(this).pushEventTo(this.el, 'media_drop_settled', { uid, token, failed, error, unavailable: !!unavailable, aborted: !!aborted })
    }
    this.el.addEventListener('brando:handed-upload-settled', this.onHandedUploadSettled)

    // A long entry opens with its first blocks (`BlockField`, "Drawn in turn"). The page
    // asks for the next ones when it has painted those it got, so what the editor does
    // meanwhile takes its turn. One they go to (`visitBlock`) it asks for at once.
    this.onWanted = ({ detail }) => this.waits() && this.askFor(detail.uid)
    document.addEventListener('brando:block-wanted', this.onWanted)
    if (this.waits()) this.more()
  },

  waits() {
    return !!this.el.querySelector('[data-block-waits]')
  },

  more() {
    const next = () => this.el.isConnected && this.askFor(null, ({ left }) => left && this.more())
    // A page in the background paints nothing
    if (document.hidden) setTimeout(next)
    else requestAnimationFrame(() => setTimeout(next))
  },

  askFor(to, then = () => {}) {
    beside(this).pushEventTo(this.el, 'more_blocks', { to }, then)
  },

  destroyed() {
    document.removeEventListener('brando:block-wanted', this.onWanted)
    this.el.removeEventListener('brando:handed-upload-settled', this.onHandedUploadSettled)
  },

  updated() {
    renumberFootnotes(this.el)
  }
})
