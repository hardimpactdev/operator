/** Vite and bun import a file's text with `?raw` (src/About.tsx: docs/privacy.md). */
declare module "*?raw" {
  const text: string;
  export default text;
}

declare module "*.svg" {
  const url: string;
  export default url;
}
