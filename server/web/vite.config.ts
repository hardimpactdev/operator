import { defineLaunchConfig } from "@nckrtl/launch-ui/vite";
import { defineConfig } from "vite-plus";

const launchConfig = await defineLaunchConfig({
    inertia: { ssr: false },
    // `Controller.action.form()` helpers (launch:setup app's forms use them).
    wayfinder: {
        formVariants: true,
    },
});

export default defineConfig(async (environment) => ({
    ...(await launchConfig(environment)),
    // design/ holds static HTML mockups, not app source.
    fmt: { ignorePatterns: [".agents/**", "design/**"] },
    // Not the tests that Composer packages ship.
    test: { include: ["resources/js/**/*.test.{ts,tsx}"] },
    staged: { "*": "vp check --fix" },
}));
