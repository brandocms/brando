- A static build's preview loads the build's scripts again, where the browser pipeline's CSRF check answered each with 403 and left the page blank.

- A static build's preview, and a site serving its published build itself, answer the build's files under `media/` on a server whose release directory holds a `media` link, where they answered 404.
