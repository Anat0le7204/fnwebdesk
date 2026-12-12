<div align="center">

<img src="docs/icon-preview.png" width="96" alt="fnwebdesk">

# fnwebdesk

**Turn your fnOS NAS into a desktop that opens in a browser tab.**

No VNC/RDP client, no Docker, no changes to your existing XRDP setup.

[![License](https://img.shields.io/badge/license-MIT-059669.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-fnOS%20%7C%20Debian%2012-0891b2.svg)](#requirements)
[![Tests](https://img.shields.io/badge/tests-129%20assertions-blue.svg)](tools/)

[中文](README.md) · [Quick start](#quick-start) · [Docs](docs/manual.md)

</div>

---

## What it is

XRDP (port 3389) is the usual way to get a remote desktop on fnOS — but RDP is a binary
protocol a browser cannot speak, and 3389 is rarely reachable from outside.

`fnwebdesk` takes a different route: run a VNC backend on the NAS and stream it to the
browser through noVNC. The result:

- One icon in the fnOS App Center → a full XFCE desktop in a new tab;
- Only **port 6081** is exposed, over **HTTPS** (drop a certificate into `/etc/fnwebdesk/tls/` and it switches to TLS automatically; falls back to HTTP when missing), works on phones and tablets; **dual-stack IPv4/IPv6**, reach it as `https://[<ipv6>]:6081/` (force IPv4-only with `FNWEBDESK_LISTEN_HOST=0.0.0.0`);
- **Close the browser and the desktop stays** on the NAS — reopen later and your windows are still there.

Two desktop sources are supported:

- **Virtual screen (default / `--split`)**: `Xvnc :1` — no monitor required.
- **GPU physical desktop (`--gpu`)**: attach `x11vnc` to the `Xorg :0` started by `startx`,
  using the real GPU output (DP monitor or a **DP dummy plug**).

```
virtual: browser ──HTTP/WS──▶ fnwebdesk.fpk:6081 ──▶ websockify:6080 ──TCP──▶ Xvnc :1 ──▶ XFCE
GPU    : browser ──HTTP/WS──▶ fnwebdesk.fpk:6081 ──▶ websockify:6080 ──TCP──▶ x11vnc :0 ──▶ Xorg (GPU) ──▶ XFCE
```

![architecture](docs/images/architecture.svg)

## Features

| | |
|---|---|
| **Zero client** | Works in any modern browser, no VNC viewer needed |
| **No Docker** | The deploy script uses the host's own XFCE, supervised by systemd |
| **Persistent session** | Xvnc never exits when the last client leaves; reconnect to the same desktop |
| **Coexists with XRDP** | Does not touch `~/.xsession`, `/etc/xrdp` or port 3389 |
| **App Center entry** | Ships an FPK with a status page `/_/` and a failure-guidance page |
| **CJK out of the box** | Detects `zh_CN.UTF-8`, mounts host fonts, no tofu boxes |
| **Diagnosable** | `diagnose` collects unit state, ports, restarts, OOM, and WS disconnect direction |

## Quick start

> Requires fnOS (Debian 12 based), XFCE, and root. Add `--with-desktop` if XFCE is missing.

```bash
# 1) deploy on the NAS
git clone https://github.com/Anat0le7204/fnwebdesk.git
cd fnwebdesk
sudo bash deploy/fnwebdesk-deploy.sh install

# 2) build (or download) the app package, then install it from App Center
make build            # → dist/fnwebdesk.fpk

# 3) click "网页桌面" in App Center
```

GPU physical desktop (monitor or DP dummy plug on the GPU):

```bash
# startx must already be running on :0
sudo bash deploy/fnwebdesk-deploy.sh install --gpu --display :0 --user your-desktop-user
# roll back to the virtual screen
sudo bash deploy/fnwebdesk-deploy.sh install --single
# remove leftovers from the old mode
sudo bash deploy/fnwebdesk-deploy.sh cleanup
```

Verify the service directly:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:6080/vnc.html   # 200
sudo bash deploy/fnwebdesk-deploy.sh status --show-password
```

## Common commands

```bash
sudo bash deploy/fnwebdesk-deploy.sh status [--show-password]
sudo bash deploy/fnwebdesk-deploy.sh passwd <new-password>
sudo bash deploy/fnwebdesk-deploy.sh diagnose --hours 12
sudo bash deploy/fnwebdesk-deploy.sh restart
sudo bash deploy/fnwebdesk-deploy.sh uninstall [--purge]
```

## Options

| Option | Default | Description |
|---|---|---|
| `--resolution 1920x1080` | `1920x1080` | Virtual screen size (ignored by `--gpu`) |
| `--user root` | `root` | User the desktop runs as; kept from the previous deploy when omitted |
| `--vnc-port 5901` | `5901` | VNC port, always bound to `127.0.0.1` |
| `--web-port 6080` | `6080` | noVNC port (the FPK proxies to it) |
| `--bind 127.0.0.1` | `127.0.0.1` | `0.0.0.0` exposes noVNC to the LAN (not recommended) |
| `--password xxx` | kept / random | VNC password (`A-Za-z0-9_.!@-`) |
| `--display :1` | `:1` (`:0` with `--gpu`) | X display to use |
| `--xauth file` | auto-detect | Xauthority for x11vnc (`startx` often uses `/tmp/serverauth.*`) |
| **`--gpu`** | off | **Attach to the existing GPU/Xorg `:0` (monitor or DP dummy plug); uses `X0tigervnc` when available so the desktop can resize with the browser** |
| **`--gpu-autostart`** | off | **With `--gpu`: add `fnwebdesk-xorg.service` so systemd runs `startx` on tty2 at boot — a desktop without anyone logging in** |
| `--no-gpu-autostart` | — | Turn the previous autostart off (remembered in `deploy.conf`) |
| `--split` | off | Split mode: Xvnc stays up, the session restarts independently |
| `--single` | — | Explicitly go back to single-process virtual-screen mode |
| `--with-desktop` | off | Install XFCE if missing |

The VNC password is **neither stored in `deploy.conf` nor pre-filled into the entry URL** — noVNC asks for it once when you open the desktop (`--autologin` is deprecated). The entry may be publicly reachable, so the password must not end up in browser history or proxy logs.

The mode is remembered in `deploy.conf` (`MODE=`), so re-running `install` without flags
(for example, to change the password) will **not** rebuild your desktop.

## Requirements

| | |
|---|---|
| OS | Debian 12 (bookworm) / fnOS 1.x |
| Desktop | XFCE 4.18 (`xfce4-session`) |
| TigerVNC | 1.12 (Debian 12 repo) or 1.13 |
| Arch | x86_64 verified; arm64 expected to work |
| Node.js | only needed to build/test — **not at runtime** |

## Known limitations

- Single user / single display; concurrent viewers share one desktop.
- HTTPS is built in: put `fullchain.pem` + `privkey.pem` into `/etc/fnwebdesk/tls/` and 6081 serves TLS (no reverse proxy needed, WebSocket included). Without a certificate it falls back to plain HTTP — never expose that to the internet.
- Desktop is **independent** from your XRDP session (XRDP sessions are created per connection).
- Screen locking is disabled inside the virtual web session (unlocking over VNC is not possible).
- `--gpu` mode mirrors the physical desktop. Browser-driven resizing works only when `tigervnc-scraping-server` is installed (the backend then prefers `X0tigervnc`, which resizes the X screen via XRandR; `x11vnc` ignores the request). If `startx` is restarted, re-run `install --gpu` so the VNC server picks up the new `/tmp/serverauth.*`. `install --gpu` also rewrites `~/.xinitrc` (`exec <cmd>` → `setsid --wait <cmd>`, original kept as `~/.xinitrc.fnwebdesk-orig` and restored on `uninstall`) so the session has no controlling terminal — otherwise a background process reading the tty gets SIGTTIN and freezes the whole desktop. In GPU mode there is **no clipboard sync** either: `X0tigervnc` (TigerVNC 1.12) does not implement VNC cut text, and `vncconfig` cannot help because it requires the VNC X extension that only TigerVNC's own `Xvnc` provides. Switching the backend back to `x11vnc` restores clipboard but loses true `SetDesktopSize`.

## Development

```bash
make test     # syntax checks + 98 deploy assertions + 31 proxy assertions (no NAS needed)
make build    # package dist/fnwebdesk.fpk
```

Tests run in a sandbox: `systemctl`, `apt-get`, `id`, `getent`, `vncpasswd` are stubbed,
and Node listens on real ports to impersonate VNC and noVNC.

## License

[MIT](LICENSE).
