- A page without a description, and without an SEO fallback description, no longer gets empty `description` and `og:description` tags; no meta tag is written without content.

- An identity without address lines no longer gets `"streetAddress": ""` in its JSON-LD, and one without any address fields gets no `address` at all.

- Every page gets `og:locale` from the request's language when its meta schema or the controller sets none, so Blueprint pages without a `language` field have one too.
