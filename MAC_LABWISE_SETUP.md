# Mac setup for labwise reverse proxy (Clash → EC2)

You already tunnel AutoDL. Labwise needs a **second** `ssh -R` process.
Clash does **not** listen on labwise — only your Mac Clash stays on `127.0.0.1:7890`.

## 1) Clash (usually no change)

- Mixed port / HTTP port: **7890**
- Bind: **127.0.0.1** (local only is correct)

## 2) Sync this repo onto the Mac

```bash
# if you already have the clone:
cd /path/to/ssh-tunnel-local-proxy
git pull   # or rsync from AutoDL: /root/autodl-tmp/ssh-tunnel-local-proxy/

chmod +x tunnel-local.sh tunnel-labwise.sh proxy-server.sh
```

New files you need:

- `config.labwise.example`
- `tunnel-labwise.sh`
- `IDENTITY_FILE` support in `tunnel-local.sh`

## 3) Create Mac-side config

```bash
cp config.labwise.example config.labwise.local
```

Edit `config.labwise.local`:

```bash
REMOTE_HOST=ec2-161-189-194-243.cn-northwest-1.compute.amazonaws.com.cn
REMOTE_PORT=22
REMOTE_USER=ubuntu
IDENTITY_FILE=~/.ssh/labwise-r3s-instance-test.pem   # PEM must exist on the Mac
LOCAL_PROXY_PORT=7890
REMOTE_PROXY_PORT=7890
```

Put the same PEM on the Mac (copy from AutoDL if needed):

`/root/autodl-tmp/taoyuzhou/.ssh/labwise-r3s-instance-test.pem` → `~/.ssh/labwise-r3s-instance-test.pem`

```bash
chmod 600 ~/.ssh/labwise-r3s-instance-test.pem
```

## 4) Optional `~/.ssh/config` on Mac (convenience only)

This does **not** create the reverse tunnel by itself; it only makes SSH easier.

```sshconfig
Host labwise
  HostName ec2-161-189-194-243.cn-northwest-1.compute.amazonaws.com.cn
  User ubuntu
  IdentityFile ~/.ssh/labwise-r3s-instance-test.pem
  IdentitiesOnly yes
  ServerAliveInterval 30
  ServerAliveCountMax 6
  TCPKeepAlive yes
```

Keep your existing AutoDL Host block as-is.

## 5) Start the labwise tunnel (second process)

Keep AutoDL tunnel running. In another terminal:

```bash
cd /path/to/ssh-tunnel-local-proxy
./tunnel-labwise.sh --background
# log: tunnel-labwise.log
```

Equivalent manual command:

```bash
ssh -CNg \
  -R 7890:127.0.0.1:7890 \
  -i ~/.ssh/labwise-r3s-instance-test.pem \
  -o ServerAliveInterval=30 \
  -o ServerAliveCountMax=3 \
  -o ExitOnForwardFailure=yes \
  -p 22 \
  ubuntu@ec2-161-189-194-243.cn-northwest-1.compute.amazonaws.com.cn
```

## 6) Enable proxy env on labwise (once tunnel is up)

From AutoDL / any shell that can SSH to labwise:

```bash
ssh -i ~/.ssh/labwise-r3s-instance-test.pem ubuntu@labwise \
  '~/bin/proxy-server.sh on --persist && ~/bin/proxy-server.sh test'
```

Expect: `127.0.0.1:7890 OPEN`, egress IP outside CN.

## Checklist

| Check | Where | Expect |
|-------|-------|--------|
| Clash 7890 | Mac | listening |
| AutoDL tunnel | Mac process | still running |
| Labwise tunnel | Mac process | `tunnel-labwise` / second ssh -R |
| `ss -lntp \| grep 7890` | labwise | `sshd` LISTEN |
| `curl -x http://127.0.0.1:7890 https://ipinfo.io/country` | labwise | JP/NL/… not CN |
| `codex --version` | labwise | 0.144.5 |
| `~/.codex/auth.json` | labwise | mode 600, already synced |
