// The page test runs headless in the web QA adapter's Chromium, which PLAYWRIGHT_BROWSERS_PATH names:
// the run downloads no browser.
import { defineConfig } from "@playwright/test";

export default defineConfig({
  testDir: "e2e",
  reporter: "list",
  workers: 1,
  outputDir: "test-results",
  use: { browserName: "chromium", headless: true },
});
