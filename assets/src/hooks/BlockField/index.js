import { renumberFootnotes } from '../../components/TipTap/extensions/Footnote'

export default app => ({
  mounted() {
    // An upload handed to a block made for a dropped file has settled
    // (`MediaDrop`): the field keeps the pending drops, so this reaches it
    // wherever the block has moved since
    this.onHandedUploadSettled = (event) => {
      const { uid, token, failed, error, unavailable, aborted } = event.detail
      this.pushEventTo(this.el, 'media_drop_settled', { uid, token, failed, error, unavailable: !!unavailable, aborted: !!aborted })
    }
    this.el.addEventListener('brando:handed-upload-settled', this.onHandedUploadSettled)
  },

  destroyed() {
    this.el.removeEventListener('brando:handed-upload-settled', this.onHandedUploadSettled)
  },

  updated() {
    renumberFootnotes(this.el)
  }
})
