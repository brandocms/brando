- An entry whose `absolute_url` reads an association its `identifier` does not (`/{@entry.category.slug}/{@entry.slug}`) now gets its URL in its identifier when it is created, updated or synced, so it links from search, pickers and the dashboard.

- A HEEx `absolute_url` that reads through an empty association (`{@entry.category.slug}` with no category) returns `nil` instead of raising.
