- Security updates: Vite 8.3.8 ([8.3.7](https://github.com/vitejs/vite/releases/tag/v8.3.7)), DOMPurify 3.5.3 ([3.5.0](https://github.com/cure53/DOMPurify/releases/tag/3.5.0)) and Terser 5.51.4 ([5.51.3](https://github.com/terser/terser/blob/v5.51.4/CHANGELOG.md)).
  DOMPurify comes with BrandoJS. Vite and Terser are in the site's own `assets` folders: run `pnpm update vite@^8.3.8`
  in `assets/backend` and `pnpm update vite@^8.3.8 terser@^5.51.4` in `assets/frontend`, build, and commit the lock files.
