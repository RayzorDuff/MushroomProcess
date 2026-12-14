#!/usr/bin/env node
/**
 * pretty-json.mjs
 *
 * Post-process an Appsmith/Airtable-style JSON export that is minified (single line)
 * into a diff-friendly pretty JSON file.
 *
 * Default behavior:
 * - Preserves key insertion order from the source JSON (best for re-import compatibility)
 * - Formats with 2-space indentation
 * - Ensures trailing newline
 *
 * Options:
 *   --in <path>            Input JSON file (required)
 *   --out <path>           Output JSON file (required)
 *   --indent <n>           Indentation spaces (default 2)
 *   --sort-keys            Recursively sort object keys (more stable diffs, but changes key order)
 *   --baseline <path>      Align Appsmith export ordering to a reviewed canonical file
 *   --crlf                 Write CRLF line endings (default is LF)
 */

import fs from "node:fs";
import path from "node:path";
import process from "node:process";

function usage(exitCode = 1) {
  const msg = `
Usage:
  node pretty-json.mjs --in "AppsmithExport.json" --out "AppsmithExport.pretty.json" [--indent 2] [--sort-keys | --baseline canonical.json] [--crlf]

Notes:
  - Default preserves key order from the source JSON.
  - Use --baseline for Appsmith round trips; writes a PRIVATE comparison candidate, not a sanitized export.
  - Baseline mode reports structural change counts and never drops new or changed values.
`;
  console.error(msg.trim());
  process.exit(exitCode);
}

function parseArgs(argv) {
  const args = {
    inPath: null,
    outPath: null,
    indent: 2,
    sortKeys: false,
    baseline: null,
    crlf: false,
  };

  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--in") args.inPath = argv[++i];
    else if (a === "--out") args.outPath = argv[++i];
    else if (a === "--indent") args.indent = Number(argv[++i]);
    else if (a === "--sort-keys") args.sortKeys = true;
    else if (a === "--baseline") { args.baseline = argv[++i]; if (!args.baseline) usage(1); }
    else if (a === "--crlf") args.crlf = true;
    else if (a === "-h" || a === "--help") usage(0);
    else {
      console.error(`Unknown arg: ${a}`);
      usage(1);
    }
  }

  if (!args.inPath || !args.outPath) usage(1);
  if (!Number.isFinite(args.indent) || args.indent < 0 || args.indent > 10) {
    throw new Error("--indent must be a number between 0 and 10");
  }

  if (args.baseline && args.sortKeys) throw new Error("--baseline and --sort-keys are mutually exclusive");
  return args;
}

function sortKeysDeep(value) {
  if (Array.isArray(value)) return value.map(sortKeysDeep);
  if (value && typeof value === "object") {
    const out = Object.create(null);
    for (const k of Object.keys(value).sort()) {
      out[k] = sortKeysDeep(value[k]);
    }
    return out;
  }
  return value;
}

// Only top-level Appsmith record sets are unordered for comparison.
// Never sort nested widget children, layouts, query parameters or on-load actions.
const sections = new Map([
  ["actionList", "id"],
  ["actionCollectionList", "id"],
  ["pageList", row => row?.unpublishedPage?.name || row?.publishedPage?.name || row?.id],
  ["datasourceList", "name"],
]);
const isObject = v => v !== null && typeof v === "object" && !Array.isArray(v);
const own = (o, k) => Object.hasOwn(o, k);

function indexRecords(rows, key) {
  if (!Array.isArray(rows)) return null;
  const map = new Map();
  for (const row of rows) {
    const id = typeof key === "function" ? key(row) : row?.[key];
    if (typeof id !== "string" || !id || map.has(id)) return null;
    map.set(id, row);
  }
  return map;
}

function align(value, base, location = [], warnings = []) {
  if (Array.isArray(value)) {
    if (!Array.isArray(base)) return value;
    const identity = location.length === 1 && sections.get(location[0]);
    if (identity) {
      const old = indexRecords(base, identity);
      const fresh = indexRecords(value, identity);
      if (old && fresh) {
        const keys = [...old.keys()].filter(k => fresh.has(k));
        keys.push(...[...fresh.keys()].filter(k => !old.has(k)).sort());
        return keys.map(k => align(fresh.get(k), old.get(k), [...location, "*"], warnings));
      }
      warnings.push(location[0] + ": missing or duplicate identities; array order retained");
    }
    return value.map((v, i) => align(v, base[i], [...location, "*"], warnings));
  }
  if (!isObject(value) || !isObject(base)) return value;
  const keys = Object.keys(base).filter(k => own(value, k));
  keys.push(...Object.keys(value).filter(k => !own(base, k)).sort());
  const out = Object.create(null);
  for (const key of keys) out[key] = align(value[key], base[key], [...location, key], warnings);
  return out;
}

// Report schema paths, never string values, record IDs, credentials or SQL.
// Only show known-safe path segments; arbitrary keys may themselves be sensitive.
const reportKeys = new Set([
  ...sections.keys(), "publishedAction", "unpublishedAction", "publishedPage",
  "unpublishedPage", "publishedCollection", "unpublishedCollection", "layouts",
  "dsl", "children", "actionConfiguration", "datasource", "datasourceConfiguration",
  "id", "gitSyncId", "pageId", "collectionId", "name", "fullyQualifiedName",
  "body", "jsonPathKeys", "dynamicBindingPathList", "dynamicTriggerPathList",
  "layoutOnLoadActions", "pluginSpecifiedTemplates", "url", "headers",
  "queryParameters", "connection", "endpoints", "authentication", "createdAt",
  "updatedAt", "deleted", "userPermissions", "policies", "widgetId", "widgetName",
  "runBehaviour", "executeOnLoad", "confirmBeforeExecute", "isValid", "invalids"
]);
function differences(a, b, location = [], counts = new Map()) {
  const key = location.map(k => k === "*" || reportKeys.has(k) ? k : "<other>").join(".") || "<root>";
  const add = kind => {
    const label = key + " [" + kind + "]";
    counts.set(label, (counts.get(label) || 0) + 1);
  };
  if (Array.isArray(a) && Array.isArray(b)) {
    const identity = location.length === 1 && sections.get(location[0]);
    const old = identity && indexRecords(a, identity);
    const fresh = identity && indexRecords(b, identity);
    if (old && fresh) {
      for (const id of new Set([...old.keys(), ...fresh.keys()])) {
        if (!old.has(id)) add("added record");
        else if (!fresh.has(id)) add("removed record");
        else differences(old.get(id), fresh.get(id), [...location, "*"], counts);
      }
    } else {
      if (a.length !== b.length) add("array length");
      for (let i = 0; i < Math.min(a.length, b.length); i++) differences(a[i], b[i], [...location, "*"], counts);
    }
  } else if (isObject(a) && isObject(b)) {
    for (const k of new Set([...Object.keys(a), ...Object.keys(b)])) {
      if (!own(a, k)) differences(undefined, b[k], [...location, k], counts);
      else if (!own(b, k)) differences(a[k], undefined, [...location, k], counts);
      else differences(a[k], b[k], [...location, k], counts);
    }
  } else if (!Object.is(a, b)) add(a === undefined ? "added" : b === undefined ? "removed" : "changed");
  return counts;
}

function privateWrite(output, data) {
  // Exclusive temporary file, then atomic rename. Never inherit a permissive output mode.
  const directory = path.dirname(output);
  const tmp = fs.mkdtempSync(path.join(directory, ".pretty-json-"));
  try {
    const file = path.join(tmp, "candidate");
    fs.writeFileSync(file, data, { encoding: "utf8", mode: 0o600, flag: "wx" });
    fs.renameSync(file, output);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

function main() {
  const args = parseArgs(process.argv);

  const raw = fs.readFileSync(args.inPath, "utf8");

  let obj;
  try {
    obj = JSON.parse(raw);
  } catch (e) {
    // Help pinpoint errors for huge single-line JSON files
    throw new Error("Failed to parse input JSON");
  }

  let toWrite = args.sortKeys ? sortKeysDeep(obj) : obj;
  if (args.baseline) {
    const output = path.resolve(args.outPath);
    if (output === path.resolve(args.baseline) || output === path.resolve(args.inPath)) {
      throw new Error("Baseline mode requires a separate output candidate");
    }
    let baseline;
    try { baseline = JSON.parse(fs.readFileSync(args.baseline, "utf8")); }
    catch { throw new Error("Failed to read baseline JSON"); }
    if (![baseline, obj].every(v => isObject(v) && [...sections.keys()].every(k => Array.isArray(v[k])))) {
      throw new Error("Baseline mode requires complete Appsmith exports");
    }
    const warnings = [];
    toWrite = align(obj, baseline, [], warnings);
    for (const warning of warnings) console.log(warning);
    const counts = differences(baseline, toWrite);
    console.log(`Structural difference groups: ${counts.size}`);
    for (const [key, count] of [...counts].sort((a,b) => b[1]-a[1] || a[0].localeCompare(b[0]))) {
      console.log(count + " " + key);
    }
    console.log("PRIVATE comparison only: review all changed values and sanitize datasources before committing.");
  }

  let pretty = JSON.stringify(toWrite, null, args.indent) + "\n";
  if (args.crlf) pretty = pretty.replace(/\n/g, "\r\n");

  fs.mkdirSync(path.dirname(args.outPath), { recursive: true });
  if (args.baseline) privateWrite(args.outPath, pretty);
  else fs.writeFileSync(args.outPath, pretty, "utf8");

  console.log(`Wrote: ${args.outPath}`);
}

try {
  main();
} catch (err) {
  console.error(err?.stack || String(err));
  process.exit(1);
}
