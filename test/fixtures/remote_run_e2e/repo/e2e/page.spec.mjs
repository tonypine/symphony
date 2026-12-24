import { expect, test } from "@playwright/test";

// A page of its own, run in the browser: the greeting its script writes is on the page.
test("the page greets the world", async ({ page }) => {
  await page.goto("data:text/html,<p id=greeting></p><script>greeting.textContent = 'Hello, world!'</script>");
  await expect(page.locator("#greeting")).toHaveText("Hello, world!");
});
