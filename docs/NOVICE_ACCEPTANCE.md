# Novice acceptance test — Appliance + Vibe Auth + Sentinel on a fresh server

**Who runs it:** someone who did not build any of this, following only
[INSTALL.md](INSTALL.md) and what the screens say. **Goal:** find every place
a first-time IT contractor gets stuck, before a firm's contractor does.

Copy this file into an issue and tick the boxes. Wherever you had to guess,
read code, ask someone, or retry, write it in the **Stuck log** at the end,
even if you got past it. A run with an empty stuck log and every box ticked is
the pass.

Plan on 2–3 hours. Do not fix anything in the repos during the run; note it.

---

## 0. Have ready (before you start the clock)

- [ ] A fresh **Ubuntu 24.04** server or VM: 4+ cores, 16 GB RAM, 100 GB disk,
      a public IP or a Cloudflare Tunnel path. Nothing else installed.
- [ ] A domain whose DNS is on Cloudflare, and a Cloudflare account login.
- [ ] An SMTP relay: host, port, username, password, From address.
- [ ] A phone with an authenticator app (for the break-glass second factor).
- [ ] This checklist and INSTALL.md open. **No other notes.**

Record: server provider/size ______ · domain ______ · start time ______

## 1. Install the appliance (INSTALL.md §1–6, domain mode)

- [ ] The installer finished and printed where the credentials are.
- [ ] The admin console opens at its https address with a valid certificate.
- [ ] `sudo vibe doctor` shows no FAIL.

## 2. Vibe Auth (INSTALL.md §7, §7a step 2)

- [ ] Apps → Vibe Auth → Enable finished without error.
- [ ] Both open in a browser: `https://<host>/auth/-/health/live/` and
      `https://<host>/vibe-auth/health`.
- [ ] `sudo vibe doctor` shows **Identity routes · vibe-auth** passing.
- [ ] Vibe Auth's first-run setup done (its admin account created).

## 3. Set up Sentinel — with two deliberate mistakes (INSTALL.md §7a)

**3a. Prerequisites screen.** Apps → Security & Compliance → **Set up Sentinel…**

- [ ] Vibe Auth shows ✔ with this server's address.
- [ ] auditd shows installed, or "the Sentinel installer installs it".
- [ ] The Cloudflare permission list appeared (not "Could not read the list").
- [ ] Continue stayed greyed out until both boxes were ticked.

**3b. Planted mistake 1: a subnet with host bits.** In the form, type the
office subnet as `192.168.1.5/24`.

- [ ] The form says what is wrong and offers **Use 192.168.1.0/24**; using it
      clears the message.

**3c. Planted mistake 2: a Cloudflare token missing a permission.** Create
the token from the list on the prerequisites screen but **leave out
Zone → DNS → Edit**. Fill in the rest correctly and press **Install Sentinel
now**.

- [ ] The install stops early (minutes, not half an hour).
- [ ] The card's failure list names the missing permission and says what to
      do, in words you could act on without reading code.
- [ ] **Copy details** copies the list and the transcript path, and no
      password.
- [ ] Fix the token in Cloudflare, then run the command the card gave
      (`sudo bash /opt/vibe-sentinel-installer/install.sh --reconfigure cloudflare`
      or `--preflight-only`); it passes.
- [ ] **Set up Sentinel** again; the install finishes (15–30 min).

**3d. After the install**

- [ ] The one-time **break-glass credential** was shown; you stored it, then
      pressed "I saved the credential — clear transcript".
- [ ] The Sentinel cards now offer Enable/Disable, and the Set up button is
      gone.
- [ ] `https://sentinel.<domain>` opens.

## 4. Single sign-on for Sentinel (INSTALL.md §7a step 8)

- [ ] Single sign-on (Vibe Auth) panel → Sentinel Core → **Register** finished
      and showed a break-glass password once; you stored it.
- [ ] Signing in at `https://sentinel.<domain>` goes to Vibe Auth and back,
      signed in.
- [ ] Signing in once at `https://sentinel.<domain>/api/auth/break-glass` as
      `vibe-breakglass` with the stored password works (Sentinel raises alert
      SENT-V-SENT-001 for it: expected).
- [ ] Mode → **both** stays; you did **not** switch to oidc_only.

## 5. Running things again is safe

- [ ] `sudo bash /opt/vibe/appliance/bootstrap.sh` again: finishes, nothing
      breaks, apps still open.
- [ ] Set up Sentinel is refused now ("already installed", with the command
      to use instead).
- [ ] `sudo bash /opt/vibe-sentinel-installer/install.sh` again (saved
      answers): finishes; Sentinel still signs in through Vibe Auth.
- [ ] `sudo vibe doctor`: no FAIL.

## 6. Every hint uses sudo

- [ ] Every Docker command you were told to type started with `sudo`, and
      nothing told you to join the `docker` group.

---

## Stuck log

| # | Step | What happened | What you did | Minutes lost |
|---|------|---------------|--------------|--------------|
| 1 |      |               |              |              |

End time ______ · Total ______ · Pass (all boxes, empty log)? ☐ yes ☐ no

Send the issue, the stuck log, and the output of `sudo vibe doctor --json`.
