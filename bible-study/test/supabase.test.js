"use strict";

// Checks for the GitHub Pages + Supabase version.
const { test } = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");

const root = path.join(__dirname, "..");
const read = rel => fs.readFileSync(path.join(root, rel), "utf8");

test("the Edge Function's reminder rules match lib/reminders.js", () => {
  // reminders.mjs is lib/reminders.js as an ES module plus a two-line header.
  const cjs = read("lib/reminders.js")
    .replace(/^"use strict";\n/m, "")
    .replace("module.exports = { dueReminders, localParts, daysBetween };", "export { dueReminders, localParts, daysBetween };");
  const esm = read("supabase/functions/kbs-push/reminders.mjs").split("\n").slice(2).join("\n");
  assert.strictEqual(esm, cjs, "copy the change from lib/reminders.js into supabase/functions/kbs-push/reminders.mjs");
});

test("pages use relative paths, so the app works in a GitHub Pages folder", () => {
  for (const file of ["public/index.html", "public/login.html", "public/app.js", "public/api.js", "public/manifest.webmanifest"]) {
    const src = read(file);
    assert.doesNotMatch(src, /(?:href|src)="\/(?!\/)/, `${file} has a root-relative href or src`);
    assert.doesNotMatch(src, /fetch\("\//, `${file} fetches a root-relative URL`);
    assert.doesNotMatch(src, /"(?:start_url|scope|src)":\s*"\//, `${file} has a root-relative manifest path`);
  }
});

test("config.js defaults to the Node server", () => {
  const window = {};
  new Function("window", read("public/config.js"))(window);
  assert.deepStrictEqual(window.KBS_CONFIG, {});
});

test("leader and admin functions check the caller's role", () => {
  const sql = read("supabase/leaders.sql");
  const body = fn => sql.split(`FUNCTION public.${fn}(`)[1].split("END $$;")[0];
  for (const fn of ["kbs_my_members", "kbs_remove_member"]) assert.match(body(fn), /PERFORM public\.kbs_require_role\(false\)/, `${fn} must be leader-only`);
  for (const fn of ["kbs_team", "kbs_set_role", "kbs_new_access_code", "kbs_access_codes", "kbs_delete_access_code"]) {
    assert.match(body(fn), /PERFORM public\.kbs_require_role\(true\)/, `${fn} must be admin-only`);
  }
  // Wrong access codes are counted, so codes can't be guessed.
  assert.match(body("kbs_activate_leader"), /kbs_code_tries/);
  assert.match(body("kbs_join_leader"), /kbs_code_tries/);
  // Push reminders only go to real push services.
  assert.match(read("supabase/pages.sql"), /fcm\\.googleapis\\.com/);
  // Nothing in leaders.sql is callable without signing in, and the tables aren't readable directly.
  assert.match(sql, /REVOKE EXECUTE[\s\S]+FROM PUBLIC, anon;/);
  assert.match(sql, /REVOKE ALL ON public\.kbs_roles, public\.kbs_members, public\.kbs_access_codes, public\.kbs_code_tries FROM anon, authenticated;/);
});

test("the Pages workflow refuses a secret key as the public key", () => {
  const wf = fs.readFileSync(path.join(root, "..", ".github/workflows/bible-study-pages.yml"), "utf8");
  assert.match(wf, /sb_secret_\*\)/);
});
