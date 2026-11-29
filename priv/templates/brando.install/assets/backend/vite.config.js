import yalcAutoUpdate from '@brandocms/brandojs/vite/yalcAutoUpdate.mjs'
import { defineConfig } from 'vite'
import { svelte } from '@sveltejs/vite-plugin-svelte'
import europa from '@brandocms/vite-plugin-europacss'

// Export these in the same environment as Phoenix; Brando.HTML reads them too.
const host = process.env.BRANDO_VITE_ADMIN_HOST ?? 'localhost'
const port = Number(process.env.BRANDO_VITE_ADMIN_PORT ?? 3333)

// https://vitejs.dev/config/
export default defineConfig({
  server: {
    host,
    port,
    // A taken port is an error, not a move to the next free one: Brando.HTML
    // loads the admin from this port, and another site's server may hold it.
    strictPort: true,
    // The admin page comes from Phoenix, so asset URLs Vite writes in
    // development (the admin's fonts) must name Vite's own origin.
    origin: `http://${host}:${port}`,
    headers: {
      'Access-Control-Allow-Origin': '*',
    },
    watch: {
      // brandojs is installed from .yalc, so `yalc update` writes it straight
      // into node_modules -- which Vite's watcher ignores by default. Without
      // this the transform cache is never invalidated and the copy from before
      // the update keeps being served, even across a hard reload. The `!`
      // re-includes just this package.
      ignored: ['!**/node_modules/@brandocms/brandojs/**'],
    },
  },
  css: {
    devSourcemap: true,
    // No PostCSS config: EuropaCSS and Vite's Lightning CSS pass do its work.
    postcss: { plugins: [] },
  },
  // The admin build writes into the site's priv/static, where a public
  // directory's files would land at the root, over the site's own favicon.ico
  // and the like. The admin's assets come from BrandoJS; it has none.
  publicDir: false,
  build: {
    manifest: 'admin_manifest.json',
    emptyOutDir: false,
    target: 'es2022',
    cssMinify: 'lightningcss',
    // The admin is one large bundle, loaded once per session (about 1.9 MB of
    // JS and 1 MB of CSS); Vite's 500 kB warning has nothing to act on here.
    chunkSizeWarningLimit: 3072,
    outDir: '../../priv/static', // <- Phoenix expects our files here
    // Maps are written without a sourceMappingURL comment, so browsers never
    // ask for them. `mix brando.digest` deletes them before release; upload
    // them to Sentry first if you want readable stack traces.
    sourcemap: 'hidden',
    rolldownOptions: {
      input: {
        admin: 'src/main.js',
      },
      output: {
        entryFileNames: `assets/admin/admin-[hash].js`,
        chunkFileNames: `assets/admin/__[name]-[hash].js`,
        assetFileNames: `assets/admin/admin-[hash].[ext]`,
      },
    },
    terserOptions: {
      mangle: true,
      safari10: true,
      format: {
        comments: false,
      },
      compress: {
        pure_funcs: ['console.info', 'console.debug', 'console.warn'],
        global_defs: {
          module: false,
        },
      },
    },
  },

  // The admin's Svelte components need no preprocessing. `configFile: false`
  // stops vite-plugin-svelte looking for (and logging about) svelte.config.js.
  //
  // `yalc publish` in brando/assets only writes to the yalc store. While
  // mix.exs takes Brando from a path (or BRANDO_YALC_FOLLOW=1), this pulls it
  // from there into this project as it lands, so the admin never runs new
  // templates against the JS from a previous publish. Otherwise it leaves the
  // copy `mix brando.assets.setup` installed alone.
  //
  // EuropaCSS compiles the admin's stylesheets with the `europa` executable,
  // using europa.json5, under one browser policy for Europa's transforms and
  // Vite's CSS minifier.
  plugins: [
    svelte({ configFile: false }),
    yalcAutoUpdate(),
    europa({
      config: './europa.json5',
      targets: ['defaults'],
    }),
  ],
})
