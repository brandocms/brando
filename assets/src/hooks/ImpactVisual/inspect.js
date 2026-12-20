// The frames are inert. Only the admin hook reads layout, and it never
// inserts markup or builds edit URLs from the page under review.
const elements = 'h1,h2,h3,h4,h5,h6,p,a,img,button,label,li,blockquote,figcaption,pre,td,th,input,textarea,select,video'
const rect = node => node.getBoundingClientRect()
const clipped = value => value === 'hidden' || value === 'clip'
const omitted = value => value?.includes('data:,impact-omitted')
// Dynamic photo URLs carry a comparison-local file number and a token for
// this environment. Keep each file number, including in layered backgrounds.
const mediaIdentity = value => value?.replace(/(\/review-image\/d-\d+)\.[\w.-]+/g, '$1')

export function visible(node, box = node && rect(node)) {
  if (!node || box.width <= 0 || box.height <= 0) return false
  if (node.checkVisibility) return node.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })
  if (getComputedStyle(node).visibility !== 'visible') return false
  for (let ancestor = node; ancestor; ancestor = ancestor.parentElement) {
    if (getComputedStyle(ancestor).opacity === '0') return false
  }
  return true
}

function measure(node, width, style, name) {
  const box = rect(node)
  const isVisible = visible(node, box)
  const issues = []
  if (isVisible) {
    if (box.left < -1 || box.right > width + 1) issues.push('overflow')
    if (name && !node.matches('img') && (
      (clipped(style.overflowX) && node.scrollWidth > node.clientWidth + 1) ||
      (clipped(style.overflowY) && node.scrollHeight > node.clientHeight + 1)
    )) issues.push('clipped')
  }
  const skipped = omitted(node.currentSrc)
  if (!skipped && node.matches('img') && node.complete && !node.naturalWidth && style.display !== 'none') issues.push('broken')
  const appearance = [style.fontSize, style.color, style.backgroundColor, style.fontFamily, style.fontWeight, style.lineHeight]
  if (node.matches('img,video')) appearance.push(style.objectFit, style.objectPosition)
  return {
    node, box, visible: isVisible, issues, name, skipped,
    key: node.id ? '#' + node.id : node.localName + ' ' + name,
    group: node.localName + '.' + node.className,
    media: [node.currentSrc, node.getAttribute('poster'), style.backgroundImage].map(mediaIdentity),
    style: appearance
  }
}

// A module may mix text and elements in a div or custom element. Leave
// descendants to their own boxes, and text inside a paragraph or link to it.
function directText(node) {
  if (node.parentElement.closest(elements)) return ''
  let text = ''
  for (const child of node.childNodes) {
    if (child.nodeType === Node.TEXT_NODE) text += child.data
  }
  return text
}

function inspect(frame) {
  if (!frame) return []
  const doc = frame.contentDocument
  const width = doc.documentElement.clientWidth
  const entries = []
  for (const node of doc.body.querySelectorAll('*')) {
    if (node.matches('style,script,option,title') || node.namespaceURI === 'http://www.w3.org/2000/svg') continue
    const semantic = node.matches(elements)
    const text = semantic ? node.getAttribute('alt') || node.textContent : directText(node)
    const name = text.trim().replace(/\s+/g, ' ')
    const style = getComputedStyle(node)
    if (semantic || name || style.backgroundImage !== 'none') entries.push(measure(node, width, style, name))
  }

  // Only flag substantial overlap between neighboring, independent text
  // elements. Images behind captions and children inside links are expected.
  let last
  for (const entry of entries) {
    if (!entry.visible || !entry.name || entry.node.matches('img,video')) continue
    if (last && !last.node.contains(entry.node)) {
      const a = last.box
      const b = entry.box
      const x = Math.min(a.right, b.right) - Math.max(a.left, b.left)
      const y = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top)
      if (x > 8 && y > Math.min(a.height, b.height) / 3) entry.issues.push('overlap')
    }
    last = entry
  }
  return entries
}

// Reserve equal content first. Inserting a heading should not make every
// heading below it appear to have changed. Pair remaining peers in order.
function pair(before, after, key) {
  const buckets = new Map()
  for (const item of before) {
    if (item.peer) continue
    if (!buckets.has(item[key])) buckets.set(item[key], [])
    buckets.get(item[key]).push(item)
  }
  for (const item of after) {
    if (item.peer) continue
    const match = buckets.get(item[key])?.shift()
    if (!match) continue
    item.peer = match
    match.peer = item
  }
}

// Compare order only among surviving, visible peers. An insertion or a
// taller paragraph shifts everything below it but doesn't reorder the page.
function rank(entries) {
  let index = 0
  for (const item of entries) {
    if (item.visible && item.peer?.visible && !item.skipped && !item.peer.skipped) item.rank = index++
  }
}

function changed(item) {
  const old = item.peer
  if (item.skipped || old?.skipped) return []
  if (!old) return item.visible ? ['added'] : []
  if (item.visible !== old.visible) return ['layout']
  if (!item.visible) return []
  const kinds = []
  if (item.name !== old.name) kinds.push('text')
  if (item.media.some((value, i) => value !== old.media[i] && !omitted(value) && !omitted(old.media[i]))) kinds.push('assets')
  if (item.rank !== old.rank ||
      Math.abs(item.box.width - old.box.width) > 1 ||
      Math.abs(item.box.height - old.box.height) > 1 ||
      Math.abs(item.box.left - old.box.left) > 1 ||
      item.style.some((value, i) => value !== old.style[i])) kinds.push('layout')
  return kinds
}

export function compare(beforeFrame, afterFrame) {
  const before = inspect(beforeFrame)
  const after = inspect(afterFrame)
  pair(before, after, 'key')
  pair(before, after, 'group')
  rank(before)
  rank(after)
  const changes = []
  const findings = []
  for (const item of after) {
    const section = { before: item.peer?.node, after: item.node }
    const kinds = changed(item)
    if (kinds.length) changes.push({ ...section, kinds })
    if (!item.visible && item.peer?.visible && !item.skipped) item.issues.push('hiddenLabel')
    for (const kind of item.issues) {
      if (!item.peer?.issues.includes(kind)) findings.push({ kind, section, name: item.name || item.node.localName })
    }
  }
  for (const item of before) {
    if (item.visible && !item.peer) changes.push({ before: item.node })
  }
  return { changes, findings }
}
