// ABOUTME: Vite config for the Crescendo SPA, served behind Caddy on the API's origin.
// ABOUTME: Same-origin is a security requirement here, not a convenience.

import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'

// The app and the API share one origin (https://www.crescendoaba.com). That is
// what lets the session live in an httpOnly cookie with no CORS and no token
// reachable from JavaScript. Caddy owns the split: API paths go to Ruby,
// everything else comes here.
export default defineConfig({
  plugins: [react()],

  server: {
    host: '0.0.0.0',
    port: 5173,

    // The browser talks to Caddy on 443, never to this port directly, so the
    // HMR socket has to be told where it is actually reachable. Without this it
    // tries ws://localhost:5173 and silently fails to reconnect.
    hmr: {
      protocol: 'wss',
      host: 'www.crescendoaba.com',
      clientPort: 443,
    },

    // Vite refuses requests whose Host header it does not recognise. Caddy
    // forwards the real hostname, so it has to be allowed explicitly.
    allowedHosts: ['www.crescendoaba.com', 'api.crescendoaba.com', 'localhost'],

    watch: {
      // The source is bind-mounted from macOS into Linux, where inotify does
      // not see the host's writes.
      usePolling: true,
      interval: 300,
    },
  },

  build: {
    outDir: 'dist',
    sourcemap: true,
  },

  test: {
    environment: 'jsdom',
    globals: true,
    setupFiles: ['./src/test/setup.ts'],
    css: true,
  },
})
