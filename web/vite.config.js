import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Der Manager (FastAPI) liefert die gebaute UI aus und proxied die API –
// deshalb relative Pfade (base "/") und kein eigener Dev-Server-Proxy nötig,
// wenn `npm run dev` neben einem laufenden Manager benutzt wird.
export default defineConfig({
  plugins: [react()],
  base: "/",
  server: {
    port: 5173,
    proxy: {
      "/api": "http://127.0.0.1:9931",
    },
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    assetsDir: "assets",
    chunkSizeWarningLimit: 900,
  },
});
