import bindPickerGrid from '../shared/pickerGrid'

export default app => ({
  mounted() {
    this.unbindGrid = bindPickerGrid(this, 'video')
  },

  destroyed() {
    this.unbindGrid()
  }
})
