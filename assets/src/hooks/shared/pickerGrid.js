export default function bindPickerGrid(hook, type, { dragRoot = hook.el, fromBar, renderThumbs } = {}) {
  const { el } = hook
  const targetComponent = el.dataset.targetComponent
  const selector = `.${type}-picker__${type}[data-id]`
  const selectEvent = `organize_select_${type}`
  let ghost

  function rowAt(target) {
    const row = target.closest(selector)
    return row && el.contains(row) ? row : null
  }

  function select(ev) {
    if (!ev.shiftKey) return
    const row = rowAt(ev.target)
    if (!row) return

    ev.stopImmediatePropagation()
    ev.preventDefault()
    const payload = { id: row.dataset.id, shift: true, meta: ev.metaKey || ev.ctrlKey }
    if (targetComponent) hook.pushEventTo(targetComponent, selectEvent, payload)
    else hook.pushEvent(selectEvent, payload)
  }

  function dragStart(ev) {
    const { dataTransfer } = ev
    if (!dataTransfer) return
    if (!rowAt(ev.target) && !fromBar?.(ev.target)) return

    const rows = el.querySelectorAll(`${selector}.organize-selected`)
    const ids = Array.from(rows, row => Number(row.dataset.id)).filter(Number.isFinite)
    if (!ids.length) return

    dataTransfer.effectAllowed = 'move'
    dataTransfer.setData('application/x-brando-selected-ids', JSON.stringify(ids))
    dataTransfer.setData('text/plain', String(ids.length))
    window.__brandoSelectedIdsDrag = ids

    ghost = document.createElement('div')
    ghost.className = `${type}-picker-drag-ghost`
    ghost.textContent = String(ids.length)
    document.body.appendChild(ghost)
    dataTransfer.setDragImage(ghost, 20, 20)
    el.classList.add('selection-dragging')
    document.body.classList.add('selection-dragging')
  }

  function dragEnd() {
    ghost?.remove()
    ghost = null
    el.classList.remove('selection-dragging')
    document.body.classList.remove('selection-dragging')
    window.__brandoSelectedIdsDrag = null
  }

  // Window capture runs before LiveView's document capture listener.
  window.addEventListener('click', select, true)
  dragRoot.addEventListener('dragstart', dragStart, true)
  dragRoot.addEventListener('dragend', dragEnd)

  function updateSelection({ selected_ids, organize_ids }) {
    const selected = new Set(selected_ids.map(String))
    const organized = new Set(organize_ids.map(String))
    const rows = el.querySelectorAll(selector)
    rows.forEach(row => {
      const id = row.dataset.id
      const isOrganized = organized.has(id)
      row.classList.toggle('selected', selected.has(id))
      row.classList.toggle('organize-selected', isOrganized)
      row.draggable = isOrganized
    })
    el.classList.toggle(`${type}-picker-grid--organizing`, organized.size > 0)
    renderThumbs?.(rows, organized)
  }

  function unbind() {
    window.removeEventListener('click', select, true)
    dragRoot.removeEventListener('dragstart', dragStart, true)
    dragRoot.removeEventListener('dragend', dragEnd)
    document.body.classList.remove('selection-dragging')
    window.__brandoSelectedIdsDrag = null
  }

  return { updateSelection, unbind }
}
