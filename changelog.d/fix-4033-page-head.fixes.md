- A page without a description, and without an SEO fallback description, no longer gets empty `description` and `og:description` tags; no meta tag is written without content.

- An identity without address lines no longer gets `"streetAddress": ""` in its JSON-LD, blank city, zip code and country are left out, and one without any address fields gets no `address` at all.

- Every page gets `og:locale` from the request's language when its meta schema, the controller and the identity's custom metas set none, so Blueprint pages without a `language` field have one too. A language without a territory (such as `de`) gives no tag.

- A page that sets `og:description` but no `description` no longer gets two `og:description` tags, and a blank `og:description` takes the page's `description`.
