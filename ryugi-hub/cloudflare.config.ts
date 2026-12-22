import { bindings, defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "ryugi-hub",
    compatibilityDate: "2026-11-01",
    entrypoint: "src/index.ts",
    workersDev: true,
    assets: {
      notFoundHandling: "single-page-application",
      runWorkerFirst: [
        "/api/*",
      ],
    },
    env: {
      DB: bindings.d1({
        name: "ryugi-hub-db",
        id: "8e024120-8524-48c2-b2a5-3a20a9bd9b75",
      }),
      ASSETS: bindings.assets(),
    },
  },
});
