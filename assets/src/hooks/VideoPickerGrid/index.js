import bindPickerGrid from '../shared/pickerGrid'

export default app => ({
  mounted() {
    this.grid = bindPickerGrid(this, 'video')
    this.handleEvent('video_picker_selection_changed', this.grid.updateSelection)
  },

  destroyed() {
    this.grid.unbind()
  }
})
