// What the Form hook has for others to call or read, by its form's element.
//
// Not as properties of the element: a name read off a form can be that of an
// input in it, so the browser makes a list of them all first, also for a name
// that isn't there. In a form with a hundred rows that took 3 ms each time, and
// it was done for each letter and for each field that came.
const forms = new WeakMap()

export default form => {
  if (!form) return {}
  if (!forms.has(form)) forms.set(form, {})
  return forms.get(form)
}
