- Cached pages and other single entries load in one lookup and stop being served as soon as their cache entries expire.

- Single-entry queries that omit `:id` from `select` skip caching so changes to the entry are visible on the next read.
