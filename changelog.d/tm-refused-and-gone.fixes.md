- A value in an HTML block that isn't valid says why, also once its editor has changed something else in the block. LiveView's mark for an input nobody has been in (`_unused_<key>`) was stored as one of the block's values, and its error was never shown after that. What is stored with it is mended when the block is next saved.

- A save that is refused says what it is about, in which block, and which colleague did it, in place of a list of field names that could be empty. The page goes there, and the cursor stays out of a field that somebody else has emptied.
