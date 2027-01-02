import { defineConfig } from 'vite'
import { fileURLToPath } from 'node:url'
import consumer from './vite.config.js'

const fixture = fileURLToPath(new URL('../../../test/javascript/tiptap/fixture.js', import.meta.url))
const editor = fileURLToPath(new URL('../../../assets/src/Presence/sharedText.js', import.meta.url))

// The same consumer plugin/runtime resolution, with no Phoenix or database.
export default defineConfig({
  ...consumer,
  root: fileURLToPath(new URL('./', import.meta.url)),
  plugins: [...consumer.plugins, { name: 'editor-fixture', resolveId(id, importer) {
    if (id === '/tiptap-fixture.js') return fixture
    // The packages that the editor has itself, and not a second copy of them
    if (importer === fixture && /^[@a-z]/.test(id)) return this.resolve(id, editor)
  } }],
  optimizeDeps: { include: ['svelte'] },
  resolve: { dedupe: ['svelte'] },
  server: { host: '127.0.0.1', port: Number(process.env.BRANDO_TIPTAP_TEST_PORT || 4488), strictPort: true, fs: { allow: [fileURLToPath(new URL('../../../', import.meta.url))] } },
})
