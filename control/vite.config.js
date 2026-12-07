import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5174,
    // Im Dev-Betrieb auf dem Proxmox-Host: die API läuft im Container.
    proxy: {
      "/api": process.env.RAVE_API_TARGET || "http://127.0.0.1:3002",
    },
  },
  build: {
    outDir: "dist",
    emptyOutDir: true,
    assetsInlineLimit: 0,
  },
  // Absolut: der Server liefert die SPA unter "/" und fällt bei unbekannten
  // Pfaden auf index.html zurück; relative Asset-Pfade würden dort brechen.
  base: "/",
});
