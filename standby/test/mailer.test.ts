// The SMTP path end to end, against a throwaway server: an alert that cannot
// be sent is only noticed on the day it is needed.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:net";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { AddressInfo } from "node:net";
import { loadMailer } from "../src/alerts/mailer.ts";

test("SMTP: signs in and delivers the message", async (t) => {
  const seen: string[] = [];
  let message = "";
  const server = createServer((s) => {
    let data = false, buf = "";
    s.write("220 test\r\n");
    s.on("error", () => { /* the client hung up */ });
    s.on("data", (d) => {
      buf += d.toString();
      for (let i = buf.indexOf("\r\n"); i >= 0; i = buf.indexOf("\r\n")) {
        const line = buf.slice(0, i); buf = buf.slice(i + 2);
        if (data) { if (line === ".") { data = false; s.write("250 ok\r\n"); } else message += line + "\n"; continue; }
        seen.push(line);
        const verb = line.slice(0, 4).toUpperCase();
        if (verb === "EHLO") s.write("250-test\r\n250 AUTH PLAIN\r\n");
        else if (verb === "AUTH") s.write("235 ok\r\n");
        else if (verb === "DATA") { data = true; s.write("354 go\r\n"); }
        else if (verb === "QUIT") s.end("221 bye\r\n");
        else s.write("250 ok\r\n");
      }
    });
  });
  await new Promise<void>((ok) => server.listen(0, "127.0.0.1", ok));
  t.after(() => { server.close(); });
  const tree = mkdtempSync(join(tmpdir(), "vs-mail-"));
  mkdirSync(join(tree, "env"));
  writeFileSync(join(tree, "env/appliance.env"), [
    "EMAIL_PROVIDER=smtp", "EMAIL_FROM=Firm Alerts <alerts@firm.test>", "SMTP_HOST=127.0.0.1",
    `SMTP_PORT=${(server.address() as AddressInfo).port}`, "SMTP_USER=u", "SMTP_PASSWORD=p", "",
  ].join("\n"));
  const mailer = await loadMailer([tree]);
  assert.equal(mailer?.describe, "SMTP");
  await mailer!.send("admin@firm.test", "Standby is behind", "First line\nSecond line");
  assert.ok(seen.includes("AUTH PLAIN " + Buffer.from("\0u\0p").toString("base64")), seen.join(" | "));
  assert.ok(seen.some((l) => l.startsWith("MAIL FROM:<alerts@firm.test>")));
  assert.ok(seen.some((l) => l.startsWith("RCPT TO:<admin@firm.test>")));
  assert.match(message, /^Subject: Standby is behind$/m);
  assert.match(message, /First line\nSecond line/);
});
