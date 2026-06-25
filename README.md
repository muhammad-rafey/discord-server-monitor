# 🛰️ server-monitor

> A tiny, dependency-light **server health watchdog** that pings a **Discord
> channel** the moment your box gets hot, runs low on memory, pegs the CPU, or
> changes IP — with the **top offending processes** attached so you know *why*.

Made for home servers, self-hosted boxes, and VPSes (especially ones **without a
static IP**). No agent, no account, no dashboard — just one Bash script and a
Discord webhook.

## What it does

- 🌡️ **Temperature** alert when the CPU hits `>= 65 °C`
- 🧠 **Memory** alert when usage goes `> 80 %`
- ⚙️ **CPU** alert when usage stays pinned at `100 %` for `>= 20 s`
- 🔎 Every alert lists the **top 5 processes by CPU and by RAM**, plus load, uptime and host
- 🌍 **IP announcements** on every reboot and whenever the public/local IP changes
- ✅ **Recovery** notice when everything is healthy again
- 🚫 **Anti-spam** cooldown · 🔁 **auto-start** on boot · ♻️ **auto-restart** on crash

Every threshold is configurable, and every message is a clean, colour-coded embed:

```text
🚨  Server Health Alert
⚙️ CPU pinned at 100% for 25s (≥ 20s)
🧠 Memory usage 86% exceeded the limit (> 80%)

🌡️ Temperature        ⚙️ CPU                 🧠 Memory
 72 °C · limit 65      100% · sustained 25s   86% · 6.9/8.0 GB · limit 80%

🔥 Top processes by CPU              💾 Top processes by RAM
PID     COMMAND       CPU%   MEM%    PID     COMMAND       CPU%   MEM%
4821    ffmpeg        99.3    2.1    1190    java           3.0   41.2
733     stress         71.0   0.1    882     postgres       1.2   12.4
```

### Plus: network announcements

It also posts the server's **public and local IP**:

- on every **boot / restart** — so you always know how to reach a server that
  has no static IP, and
- whenever the **public or local IP changes** while running.

Point these at a separate channel (e.g. `#homeserver`) by setting
`IP_WEBHOOK_URL`, or leave it empty to share the main alert channel.

---

## "Every 5 seconds" and cron

Plain cron can't run more often than **once per minute**, so a true 5-second
check is done by a small daemon that loops internally and is kept alive by a
supervisor. Two supported ways to run it:

- **systemd service** (recommended) — auto-starts on boot, restarts on crash.
- **`@reboot` cron entry** — if you'd rather not use systemd (see below).

---

## Install (systemd, recommended)

```bash
git clone https://github.com/muhammad-rafey/discord-server-monitor.git
cd discord-server-monitor
sudo ./install.sh        # installs to /opt/server-monitor and enables the service
```

`install.sh` creates `/opt/server-monitor/config.env` from the example on first
run. Add your webhook and restart:

```bash
# 1. add your webhook URL (Discord → Server Settings → Integrations → Webhooks)
sudoedit /opt/server-monitor/config.env      # set DISCORD_WEBHOOK_URL="..."

# 2. apply it
sudo systemctl restart server-monitor

# 3. confirm Discord delivery works
sudo /opt/server-monitor/monitor.sh test

# 4. follow live logs
journalctl -u server-monitor -f
```

## Install (cron alternative)

If you prefer cron, install the files and add a `@reboot` job that launches the
daemon under a lock so only one copy ever runs.

> **Use cron _instead of_ systemd, not alongside it.** If you already ran
> `install.sh`, disable the service first:
> `sudo systemctl disable --now server-monitor`. (The daemon also self-locks, so
> a stray second copy exits cleanly — but pick one supervisor regardless.)

```bash
sudo install -d /opt/server-monitor
sudo install -m 0755 monitor.sh /opt/server-monitor/monitor.sh
cp config.env.example config.env       # then edit config.env and add your webhook
sudo install -m 0640 config.env /opt/server-monitor/config.env

# add to root's crontab (crontab -e):
@reboot /usr/bin/flock -n /run/server-monitor.lock /opt/server-monitor/monitor.sh run >> /var/log/server-monitor.log 2>&1
```

Start it now without rebooting:

```bash
sudo flock -n /run/server-monitor.lock /opt/server-monitor/monitor.sh run \
    >> /var/log/server-monitor.log 2>&1 &
```

---

## Configuration

Copy `config.env.example` to `config.env` (the installer does this for you) and
edit it — it's sourced at startup. Highlights:

| Variable | Default | Meaning |
|----------|---------|---------|
| `DISCORD_WEBHOOK_URL` | _(empty)_ | Your webhook. **Until set, alerts are logged, not sent** — the watchdog still runs. |
| `TEMP_THRESHOLD` | `65` | Alert when temperature ≥ this many °C. |
| `RAM_THRESHOLD` | `80` | Alert when memory usage > this percent. |
| `CPU_THRESHOLD` | `99` | CPU percent treated as "100 %" (readings are noisy). |
| `CPU_SUSTAIN_SECONDS` | `20` | CPU must stay high this long before alerting. |
| `CHECK_INTERVAL` | `5` | Seconds between samples. |
| `ALERT_COOLDOWN` | `300` | Minimum seconds between repeat alerts for the same condition (anti-spam). |
| `TOP_N` | `5` | Processes listed per table. |
| `NOTIFY_ON_START` / `NOTIFY_ON_RECOVERY` | `true` | Post boot / recovery notices. |

Change a value, then `sudo systemctl restart server-monitor`.

---

## How alerting behaves

- **No spam.** While a condition persists, it re-alerts at most once per
  `ALERT_COOLDOWN` (default 5 min). A brand-new condition appearing alerts
  immediately even within the cooldown.
- **Recovery notice.** When everything returns to normal, a green "recovered"
  embed is posted (toggle with `NOTIFY_ON_RECOVERY`).
- **CPU sustain.** CPU is measured per interval from `/proc/stat`; the alert
  only fires once usage has stayed at/above the threshold for the full
  `CPU_SUSTAIN_SECONDS` window.

---

## Requirements

- `bash`, `curl`, `jq` (required)
- `lm-sensors` (optional — falls back to `/sys/class/thermal` if absent)

Run `sudo sensors-detect` once after installing lm-sensors for best temperature
coverage.

---

## Commands

```bash
monitor.sh run     # the watchdog loop (default)
monitor.sh once    # a single check, then exit — handy for testing thresholds
monitor.sh test    # post a test embed to Discord to verify the webhook(s)
monitor.sh ip      # post the current public + local IP to the network channel
```

## Uninstall

```bash
sudo systemctl disable --now server-monitor
sudo rm /etc/systemd/system/server-monitor.service
sudo systemctl daemon-reload
sudo rm -rf /opt/server-monitor
```
