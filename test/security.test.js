"use strict";

// Checks the lead generator's page-side guards, by pulling the two helpers out of public/index.html.
const { test } = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");

const html = fs.readFileSync(path.join(__dirname, "../public/index.html"), "utf8");
const grab = re => { const m = html.match(re); assert.ok(m, `missing ${re}`); return m[0]; };
const safeUrl = new Function(grab(/function safeUrl\(u\)\{.*\}/) + "; return safeUrl;")();
const cq = new Function(grab(/const cq=v=>\{.*\};/) + "; return cq;")();

test("lead links only open web addresses", () => {
  assert.strictEqual(safeUrl("https://example.com/a"), "https://example.com/a");
  assert.strictEqual(safeUrl("HTTP://example.com"), "HTTP://example.com");
  assert.strictEqual(safeUrl("example.com"), "https://example.com");
  assert.strictEqual(safeUrl("javascript:alert(1)"), "#");
  assert.strictEqual(safeUrl(" JavaScript:alert(1)"), "#");
  assert.strictEqual(safeUrl("data:text/html,<script>alert(1)</script>"), "#");
  assert.strictEqual(safeUrl(""), "#");
  // Every link to a lead's website or profile goes through safeUrl.
  assert.doesNotMatch(html, /href="\$\{esc\(l\.(website|social)\)\}"/);
});

test("CSV exports can't run spreadsheet formulas", () => {
  assert.strictEqual(cq("=HYPERLINK(\"http://x\")"), "\"'=HYPERLINK(\"\"http://x\"\")\"");
  assert.strictEqual(cq("@SUM(A1)"), "'@SUM(A1)");
  assert.strictEqual(cq("+cmd"), "'+cmd");
  assert.strictEqual(cq("-cmd"), "'-cmd");
  assert.strictEqual(cq("+1 555 0100"), "+1 555 0100");
  assert.strictEqual(cq("-25"), "-25");
  assert.strictEqual(cq("Jane Doe"), "Jane Doe");
  assert.strictEqual(cq("a, b"), "\"a, b\"");
});
