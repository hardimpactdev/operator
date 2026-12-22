import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
export default defineConfig({
  plugins: [react()],
  server: {
    port: 1420, strictPort: true,
    watch: { ignored: ["**/src-tauri/target/**", "**/src-tauri/binaries/**", "**/native/.build/**"] },
  },
  clearScreen: false,
  build: { rollupOptions: { input: { main: "index.html", overlay: "overlay.html", history: "history.html" } } },
});
