import pendingInputs from './pendingInputs.js'
import { heldIn, samePlace, unheard, where } from './unstored.js'

// The page's one record of what this editor is typing (`pendingInputs.js`), shared by the
// LiveSocket's patch callbacks and the hooks.
export default pendingInputs({ unheard, heldIn, where, samePlace })
