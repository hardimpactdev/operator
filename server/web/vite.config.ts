import { fileURLToPath } from "node:url";
import { defineLaunchConfig } from "@nckrtl/launch-ui/vite";
import { defineConfig } from "vite-plus";

const launchConfig = await defineLaunchConfig({
    inertia: { ssr: false },
    // `Controller.action.form()` helpers (launch:setup app's forms use them).
    wayfinder: {
        formVariants: true,
    },
});

// Vitest starts a Vite server of its own. The Laravel plugin takes that for the dev server: it refuses
// to run in CI, and elsewhere deletes `public/hot`, which cuts off a dev server that is running. The
// tests need none of the app's plugins, only the `@` alias that the Laravel plugin would add.
const appConfig: typeof launchConfig = process.env.VITEST
    ? async () => ({
          resolve: { alias: { "@": fileURLToPath(new URL("./resources/js", import.meta.url)) } },
      })
    : launchConfig;

export default defineConfig(async (environment) => ({
    ...(await appConfig(environment)),
    // design/ holds static HTML mockups, not app source.
    fmt: { ignorePatterns: [".agents/**", "design/**"] },
    // Not the tests that Composer packages ship.
    test: { include: ["resources/js/**/*.test.{ts,tsx}"] },
    staged: { "*": "vp check --fix" },
}));
