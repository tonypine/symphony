import { expect, test } from "@playwright/test";
import { query } from "../site/database.mjs";

// A page of its own, run in the browser: the greeting its script writes is on the page.
test("the page greets the world", async ({ page }) => {
  await page.goto("data:text/html,<p id=greeting></p><script>greeting.textContent = 'Hello, world!'</script>");
  await expect(page.locator("#greeting")).toHaveText("Hello, world!");
});

// The database the run started for the tests (DATABASE_URL), with the row the migration before them put in it.
// It is the tests' own, beside the one the site itself reads on the same server.
test("the tests' own database holds the greeting", async () => {
  expect(await query("select current_database()")).toEqual(["tests"]);
  expect(await query("select greeting from greetings")).toEqual(["Hello from the database"]);
});
