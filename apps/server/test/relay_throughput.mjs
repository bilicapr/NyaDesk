// Provision temporary loopback identities with the same flow as verify.mjs.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { base } from "./support/http.mjs";
import { identity, register } from "./support/devices.mjs";

assert.equal(base.hostname, "127.0.0.1");
const [a, b] = await Promise.all(["A", "B"].map(async name => {
  const device = await identity();
  return (await register(device, "relay bench " + name)).token;
}));
const child = spawn("go", ["test", "-count=1", "-timeout=8m", "-v", "-run", "^TestLocalRelayThroughput$", "./internal/relay"], {
  cwd: new URL("../../network/", import.meta.url),
  env: { ...process.env, NYA_BENCH_URL: base.origin, NYA_BENCH_A: a, NYA_BENCH_B: b },
  stdio: "inherit",
});
const [code] = await once(child, "exit");
process.exitCode = code ?? 1;
