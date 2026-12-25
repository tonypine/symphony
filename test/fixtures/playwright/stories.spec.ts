import { expect, test } from "@playwright/test";
import { check } from "./story";

test("the gallery has stories", () => { expect(1).toBeGreaterThan(0); });

for (const id of ["button--default", "button--default-wide", "header--phone (400px)"]) {
  for (const theme of ["light", "dark"]) {
    test(`${id} in ${theme} renders and passes axe`, async ({}, testInfo) => {
      check(id !== "button--default" || theme === "light", testInfo.project.name);
    });
  }
}

test.describe("states", () => {
  test("opens", { tag: "@slow" }, () => { expect({ a: 1 }).toEqual({ a: 2 }); });
  test("now and then", ({}, testInfo) => { expect(testInfo.retry).toBe(1); });
  test.skip("left out", () => {});
  test("times out", async () => { test.setTimeout(200); await new Promise(() => {}); });
  test("known fault", () => { test.fail(); expect(1).toBe(2); });
});
