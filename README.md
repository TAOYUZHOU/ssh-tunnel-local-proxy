# ssh-tunnel-local-proxy

Use an **SSH reverse tunnel** so a remote server (AutoDL, cloud VM, etc.) sends outbound HTTP(S) traffic through your **local** Clash / proxy client.

```
Remote curl/pip/agent  →  127.0.0.1:7890  →  SSH -R  →  local Clash :7890  →  Internet
```

Two scripts, run on different machines:

| Script | Where | Role |
|--------|-------|------|
| `tunnel-local.sh` | **Local** (your laptop) | `ssh -R` forwards remote `:7890` to local Clash |
| `proxy-server.sh` | **Remote** server | Sets `HTTP_PROXY` / `HTTPS_PROXY` to `127.0.0.1:7890` |

---

## Local setup (your machine)

**Requirements:** Clash (or any HTTP proxy) with **mixed-port `7890`** on `127.0.0.1`.

```bash
git clone https://github.com/TAOYUZHOU/ssh-tunnel-local-proxy.git
cd ssh-tunnel-local-proxy
chmod +x tunnel-local.sh proxy-server.sh

cp config.example config.local
# Edit config.local — copy host/port from your cloud SSH login command
```

`config.local` example:

```bash
REMOTE_HOST=region-xxx.autodl.com
REMOTE_PORT=42151
REMOTE_USER=root
LOCAL_PROXY_PORT=7890    # Clash mixed-port
REMOTE_PROXY_PORT=7890   # port opened on remote 127.0.0.1
```

Start Clash, then start the tunnel:

```bash
./tunnel-local.sh              # foreground (keep terminal open)
./tunnel-local.sh --background # background + log to tunnel-local.log
./tunnel-local.sh --no-retry   # single attempt, no auto-reconnect
```

### Labwise (second tunnel, same Clash)

AutoDL and labwise each need their **own** `ssh -R` process. Clash still only
listens on the Mac.

```bash
cp config.labwise.example config.labwise.local
# edit IDENTITY_FILE / host; put PEM on the Mac
./tunnel-labwise.sh --background
```

See [MAC_LABWISE_SETUP.md](./MAC_LABWISE_SETUP.md) for the full Mac checklist.

The tunnel auto-reconnects by default, with exponential backoff from
`RETRY_MIN_DELAY` (5s) up to `RETRY_MAX_DELAY` (60s). It also rotates a healthy
SSH session after `TUNNEL_MAX_AGE_SECONDS` (6 hours by default), then reconnects.
This bounds the lifetime of reverse-forwarding channels and limits the impact
of a client-side socket leak. Set `TUNNEL_MAX_AGE_SECONDS=0` to disable the
scheduled rotation. Backoff is needed because the remote port can stay bound
by the previous session until its server-side keepalive expires.

For a macOS `launchd` job, run the script in the foreground from the plist so
`launchd` supervises the reconnect loop directly. A typical configuration uses
`SSH_HOST=gpu4090root` in `config.local`; the alias's host, port, and key come
from `~/.ssh/config`.

Equivalent manual command:

```bash
ssh -CNg -R 7890:127.0.0.1:7890 -p <PORT> root@<HOST>
```

---

## Remote setup (AutoDL / cloud VM)

Copy `proxy-server.sh` to the server (or clone the repo there).

**One-time (persist in new shells):**

```bash
chmod +x proxy-server.sh
./proxy-server.sh on --persist
./proxy-server.sh test
```

**Current shell only:**

```bash
./proxy-server.sh on
source ~/.local-proxy.env
```

**Check / disable:**

```bash
./proxy-server.sh status
./proxy-server.sh off
```

This writes `~/.local-proxy.env` and optionally appends a block to `~/.bashrc`. Tools that respect `HTTP_PROXY` / `HTTPS_PROXY` (curl, pip, npm, many agents) will use the tunnel automatically.

---

## Typical workflow

1. **Local:** start Clash → `./tunnel-local.sh`
2. **Remote:** `./proxy-server.sh on` (or `--persist` once)
3. **Remote:** `curl https://ipinfo.io/ip` — should show your **local egress IP**
4. When done: remote `./proxy-server.sh off`; local Ctrl+C tunnel (or kill background ssh)

---

## Coexistence: Clash + system VPN client (e.g. LetsVPN)

You can run a **system VPN client** (LetsVPN / other TUN VPN) for local apps **and** keep this reverse tunnel working. The key is to treat them as different layers:

| Layer | Who | Role |
|-------|-----|------|
| **Ingress for remote traffic** | Clash `mixed-port 7890` | Always required. Remote SSH `-R` lands here. |
| **Egress for remote traffic** | Clash rules / proxy group | Usually your subscription nodes (e.g. JMS). |
| **Local apps (browser, etc.)** | LetsVPN TUN / system VPN | Optional; independent of the reverse tunnel. |

### Traffic path when both are running

```
Remote process
  → remote 127.0.0.1:7890
  → SSH reverse tunnel (-R)
  → local Clash :7890          ← always Clash (not LetsVPN)
  → Clash select / rules
      ├─ proxy node (JMS, …)   ← preferred egress
      └─ DIRECT                ← follows OS default route
                                   (= LetsVPN if its TUN is up)
```

**Remote reverse-proxy traffic always enters Clash first.**  
LetsVPN only affects:

1. Local apps that use the system tunnel, and  
2. Clash `DIRECT` (and Clash’s own dial to proxy servers, if the VPN owns the default route).

### Red lines (do not break the reverse tunnel)

1. **Keep Clash running** and listening on **`127.0.0.1:7890`**. Do not quit Clash while remotes need egress.
2. **Do not change Clash `mixed-port` away from `7890`** unless you also update every tunnel (`-R …:127.0.0.1:<port>`) and any local rate-limit relay upstream.
3. Avoid **Clash Global + DIRECT** while the system VPN is **off** — that makes remote traffic go raw ISP / wall.
4. Cursor / VS Code may listen on **`[::1]:7890`** (IPv6 localhost) for unrelated port forwarding. That does **not** replace Clash on **`127.0.0.1:7890`** (IPv4). Reverse tunnels must target IPv4 Clash.

### Switching VPN without breaking remotes

| Goal | What to do | Reverse tunnel |
|------|------------|----------------|
| Use Clash nodes | Clash Rule + select subscription group; LetsVPN on/off both OK | OK as long as Clash:7890 is up |
| Prefer system VPN egress | Clash select → `DIRECT` (or fallback to DIRECT) **and** keep LetsVPN connected | OK (Clash still terminates the tunnel) |
| Stop system VPN | Fine if Clash still has working nodes | OK |
| Stop Clash / move port | — | **Breaks remotes** |

Optional Clash `fallback` group (recommended when you also run LetsVPN):

```yaml
- name: auto-fallback
  type: fallback
  proxies:
    - JMS-自动选择   # or your url-test / select group
    - DIRECT         # falls back to OS route → LetsVPN when online
  url: http://www.gstatic.com/generate_204
  interval: 60
```

Point your main `select` group at `auto-fallback`. Remotes keep using `7890`; when subscription nodes fail, Clash falls back to DIRECT / LetsVPN automatically.

### Optional: rate-limited local relay

If multiple remotes share one Clash uplink, put a local TCP rate-limit relay in front of Clash:

```
Remote :7890 → SSH -R → local 127.0.0.1:17890 (relay) → Clash 127.0.0.1:7890
```

Set `LOCAL_PROXY_PORT=17890` in `config.local` for that host. Clash itself must still listen on **7890** as the relay upstream.

### Local shell / CLI tip

Do **not** export `http_proxy=http://127.0.0.1:7890` in your laptop shell while Clash is down or the port is not a real proxy — tools like Codex will fail with “error sending request”. Prefer:

- system VPN / Clash TUN / system proxy for GUI apps, and  
- `unset http_proxy https_proxy all_proxy` in `~/.zshrc` unless you intentionally want CLI → Clash.

Remote shells still use `proxy-server.sh` → `127.0.0.1:7890` (the reverse tunnel), which is correct.

---

## Troubleshooting

| Symptom | Fix |
|---------|-----|
| `7890 not reachable` on remote | Tunnel not running locally, or SSH disconnected |
| Local error “proxy not listening” | Start Clash first; confirm mixed-port is `7890` on **127.0.0.1** |
| curl works with `--proxy` but not in shell | Run `./proxy-server.sh on` or `source ~/.local-proxy.env` |
| Tunnel drops or stalls | Auto-reconnect and six-hour rotation are on by default; check `tunnel-local.log` / `tunnel-labwise.log` |
| Remotes die after “changing Clash port” | Point tunnels / relay back to Clash `7890` |
| Remotes die after quitting Clash | Start Clash again; VPN client alone cannot replace `:7890` ingress |

Remote check:

```bash
ss -tln | grep 7890
./proxy-server.sh status
```

Local check:

```bash
# Clash mixed-port (IPv4) must be open
nc -z 127.0.0.1 7890 && echo OK
curl -s -x http://127.0.0.1:7890 https://www.google.com/generate_204 -o /dev/null -w '%{http_code}\n'
```

---

## Notes

- Only **one port** (`7890` by default) is forwarded. Set `ALL_PROXY` to the same HTTP URL — do not point at a local SOCKS port unless you forward it separately.
- `NO_PROXY` skips localhost and private networks.
- `config.local` is gitignored; never commit SSH credentials.

## License

MIT
