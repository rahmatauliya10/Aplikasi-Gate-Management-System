import { defineConfig } from 'vitest/config'
import vue from '@vitejs/plugin-vue'
import { fileURLToPath } from 'node:url'

export default defineConfig({
  plugins: [vue()],
  resolve: {
    alias: {
      // Vitest 4 on Windows cannot resolve root-relative public asset URLs (file:///...) without a drive letter.
      '/Latar_belakang.png': fileURLToPath(new URL('./public/Latar_belakang.png', import.meta.url)),
      '/logo_white.png': fileURLToPath(new URL('./public/logo_white.png', import.meta.url)),
      '/favicon.png': fileURLToPath(new URL('./public/favicon.png', import.meta.url)),
    },
  },
  test: {
    environment: 'happy-dom',
    include: ['src/**/*.spec.{js,ts}', 'src/**/*.test.{js,ts}'],
  },
})
