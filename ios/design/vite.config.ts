import react from "@vitejs/plugin-react";
import { defineConfig } from "vite";

// An optional annotation tool can listen on 127.0.0.1:4850; Vite publishes it at /__orbit/annotator
// on the page's origin, where an annotating browser looks for it.
export default defineConfig({
  plugins: [react()],
  server: {
    proxy: {
      "/__orbit/annotator": {
        target: "http://127.0.0.1:4850",
        rewrite: (path) => path.replace(/^\/__orbit\/annotator/, "") || "/",
      },
    },
  },
});
