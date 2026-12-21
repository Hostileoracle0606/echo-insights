// Runs before mem0ai is loaded in any Mem0 Lambda (imported first by mem0-runtime.mjs, and again by
// createMem0FromConfig right before its dynamic import).
//
// 1. Telemetry off. mem0ai posts usage events to PostHog unless MEM0_TELEMETRY is "false"; it reads the
//    variable once, when the module is evaluated. The CDK stack sets it too (mem0Environment).
// 2. Console guard. mem0ai logs with console.* and passes the error object, whose message can quote the
//    model's reply or a note ("Error parsing extraction response:", e). Journal content must never reach
//    CloudWatch (LM-44), so every console method is replaced by one that records only the level and the
//    error class. A line our own safeLog wrote is let through only if it is exactly what sanitizeLogFields
//    would produce from it (so it is already safe by construction).

import { errorClass, sanitizeLogFields } from "./safe-log.mjs";

const LEVELS = ["error", "warn", "log", "info", "debug"];
const SAFE_SOURCE = /^[A-Za-z0-9_.:-]{1,64}$/;

/** The line itself when it is a safeLog line (JSON whose fields survive sanitizing unchanged), else null. */
export function alreadySafeLine(args) {
  if (args.length !== 1 || typeof args[0] !== "string") return null;
  let parsed;
  try {
    parsed = JSON.parse(args[0]);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
  const { source, ...fields } = parsed;
  if (typeof source !== "string" || !SAFE_SOURCE.test(source)) return null;
  const again = JSON.stringify({ source, ...sanitizeLogFields(fields) });
  return again === args[0] ? args[0] : null;
}

/** What a guarded console call writes: the level and the class of the first Error argument, nothing else. */
export function guardedLine(level, args) {
  const error = args.find((a) => a instanceof Error);
  return JSON.stringify({ source: "mem0", event: "console", level, errorClass: error ? errorClass(error) : "none" });
}

const METRIC_NAMES = new Set(["DrainHeartbeat", "ErasuresStuck", "ErasuresOverdue"]);

/**
 * One CloudWatch embedded-metric-format line (namespace EchoInsights/Mem0): known metric names and finite
 * numbers only, so it can never carry text. The erasure alarms (infra-stack.ts) read these.
 */
export function metricLine(values, nowMs = Date.now()) {
  const metrics = Object.entries(values ?? {}).filter(
    ([name, value]) => METRIC_NAMES.has(name) && typeof value === "number" && Number.isFinite(value),
  );
  return JSON.stringify({
    _aws: {
      Timestamp: nowMs,
      CloudWatchMetrics: [{
        Namespace: "EchoInsights/Mem0",
        Dimensions: [[]],
        Metrics: metrics.map(([name]) => ({ Name: name, Unit: "Count" })),
      }],
    },
    ...Object.fromEntries(metrics),
  });
}

/**
 * Writes [metricLine] straight to stdout, past the console guard (the line is numbers only). Not through
 * console: with the stack's JSON log format Lambda wraps console lines in {"message": "..."}, and CloudWatch
 * reads a metric only from a line that is itself the embedded-metric object.
 */
export function emitMetrics(values) {
  process.stdout.write(`${metricLine(values)}\n`);
}

export function installMem0Guard({ env = process.env, target = console } = {}) {
  env.MEM0_TELEMETRY = "false";
  if (target.__mem0Guarded) return;
  const write = target.log.bind(target);
  for (const level of LEVELS) {
    target[level] = (...args) => write(alreadySafeLine(args) ?? guardedLine(level, args));
  }
  Object.defineProperty(target, "__mem0Guarded", { value: true });
}

installMem0Guard();
