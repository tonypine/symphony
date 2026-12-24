import assert from "node:assert/strict";
import { test } from "node:test";
import { entryAddress, known, listEntries, storyDrawn } from "../lib/catalog.mjs";
import { withDensity } from "../lib/picture_density.mjs";

const catalog = { kind: "storybook", url_template: "http://127.0.0.1:6006/iframe.html?id={component}--{state}&globals=theme:{appearance}" };
const base = "http://127.0.0.1:6006";
const entries = {
  "header--docs": { id: "header--docs", type: "docs" },
  "header--default": { id: "header--default", type: "story" },
  "reading-column--with-lead": { id: "reading-column--with-lead", type: "story" },
  "header--signed-in": { id: "header--signed-in", type: "story" },
};
const answers = (index) => async (address) => ({ ok: true, json: async () => ({ v: 5, entries: index, address }) });

test("an entry's address is the template with its component, state and appearance", () => {
  assert.equal(entryAddress(catalog, { component: "header", state: "signed in", appearance: "dark" }), "http://127.0.0.1:6006/iframe.html?id=header--signed%20in&globals=theme:dark");
});

test("a catalog with no address, and one that names no state, are refused with what they lack", () => {
  assert.throws(() => entryAddress(undefined, {}), { code: "not_found" });
  assert.throws(() => entryAddress({ kind: "storybook", url_template: "/iframe.html?id={component}" }, {}), { code: "invalid_params" });
});

test("a Storybook's entries are its stories by component, its docs pages left out", async () => {
  const asked = [];
  const fetchPage = async (address) => {
    asked.push(address);
    return answers(entries)(address);
  };
  assert.deepEqual(await listEntries(catalog, base, fetchPage), [
    { component: "header", states: ["default", "signed-in"] },
    { component: "reading-column", states: ["with-lead"] },
  ]);
  assert.deepEqual(asked, ["http://127.0.0.1:6006/index.json"]);
});

test("a list that cannot be read, an address with no story id and a page that is no Storybook say so", async () => {
  await assert.rejects(listEntries(catalog, base, async () => ({ ok: false, status: 404 })), { code: "adapter_fault", detail: /index\.json, could not be read: HTTP 404/ });
  const apart = { kind: "storybook", url_template: "/frame?component={component}&state={state}" };
  await assert.rejects(listEntries(apart, base, answers(entries)), { code: "invalid_params" });
  await assert.rejects(listEntries({ ...catalog, kind: "url" }, base, answers(entries)), { code: "gap" });
});

test("an entry the Storybook lacks is refused naming what it has", async () => {
  await known(catalog, base, answers(entries), { component: "header", state: "default" });
  await assert.rejects(known(catalog, base, answers(entries), { component: "footer", state: "default" }), { code: "not_found", detail: /no component footer\. It has: header, reading-column/ });
  await assert.rejects(known(catalog, base, answers(entries), { component: "header", state: "gone" }), { code: "not_found", detail: /no state gone\. It has: default, signed-in/ });
  // A page of another kind is asked as it is: nothing lists what it holds.
  await known({ ...catalog, kind: "url" }, base, async () => assert.fail("asked for a list"), { component: "footer", state: "default" });
});

test("a story that drew is answered; Storybook's error is the story's; one that never draws is a timeout", async () => {
  const page = (outcome) => ({ waitForFunction: async () => ({ jsonValue: async () => outcome }) });
  const entry = { component: "header", state: "default" };
  await storyDrawn(page({ drawn: true }), catalog, entry);
  await assert.rejects(storyDrawn(page({ error: "title is not defined" }), catalog, entry), { code: "adapter_fault", detail: /header in default did not draw.*title is not defined/ });
  const never = { waitForFunction: async () => Promise.reject(new Error("Timeout 10000ms exceeded.\nCall log")) };
  await assert.rejects(storyDrawn(never, catalog, entry), { code: "timeout", detail: /had not drawn after 10000 ms: Timeout 10000ms exceeded\.$/ });
});

test("a picture's file says its density: 144 pixels an inch at 2, so it shows at the page's own size", () => {
  const png = Buffer.concat([Buffer.alloc(33), Buffer.from("the rest")]);
  const marked = withDensity(png, 2);
  assert.equal(marked.length, png.length + 21);
  assert.deepEqual([marked.toString("latin1", 37, 41), marked.readUInt32BE(41), marked.readUInt32BE(45), marked[49]], ["pHYs", 5669, 5669, 1]);
  assert.equal(marked.toString("latin1", 54), "the rest");
});
