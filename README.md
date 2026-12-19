# TG WS GUARD

**English** · [Русский](README.ru.md)

Automated installation of [TG WS Proxy](https://github.com/Flowseal/tg-ws-proxy) with optional server protection, based on TG Web Guard.

**Version:** [dev · development](https://github.com/itsplaqlv/tg-ws-guard/tree/dev) · **Related:** [TG Web Guard](https://github.com/itsplaqlv/tg-web-guard)

## Requirements

- Clean, dedicated VPS running Debian 12+ or Ubuntu 22.04+ (x86_64, systemd).
- Root access via SSH and a public IPv4 address (or forwarded TCP port). Only trusted users should have local access to the server.
- At least 2 GiB free disk space on `/` and 768 MiB on an executable `/var/tmp` or `/tmp`. Recommended: at least 1 GiB RAM plus swap.
- Access to APT repositories, GitHub and PyPI for installation.
- Allow SSH and TCP 1443 in the provider firewall. TCP 1443 must be free. No domain ownership or VPS TLS certificate is required. Fake TLS needs a reachable external HTTPS hostname.

## Installation

> [!IMPORTANT]
> Testing version from the `dev` branch. No stable release is available yet. The branch contents may change.

Review [bootstrap.sh](https://github.com/itsplaqlv/tg-ws-guard/blob/dev/bootstrap.sh) and [install.sh](https://github.com/itsplaqlv/tg-ws-guard/blob/dev/install.sh). Connect via SSH as `root` (for example, `ssh root@SERVER_IP`) and run the entire block. Missing basic dependencies are installed before the setup prompts.

```bash
bash -c '
[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 1; }
if ! command -v curl >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    apt-get -o APT::Update::Error-Mode=any update &&
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y --no-remove --no-install-recommends curl ca-certificates &&
    update-ca-certificates || exit 1
fi
s=$(curl -fsSL --proto =https --proto-redir =https --connect-timeout 15 --max-time 120 https://raw.githubusercontent.com/itsplaqlv/tg-ws-guard/dev/bootstrap.sh) &&
[[ -n $s ]] && bash -n <<<"$s" && bash -s -- --dev <<<"$s"
'
```

1. Select the options. Enter `Y` for yes, `N` for no, or press Enter to accept the default. If enabling Fake TLS, enter the masking hostname.
2. Enter `Y` at `Proceed` to start the installation.
3. If enabling a new firewall, keep the current SSH session open. Open a second SSH connection and confirm `Second SSH session connected` within 3 minutes, only after it succeeds.
4. Save the private proxy link and open it in Telegram. Check the connection from another network.

The `main` branch is reserved for stable releases. Until the first release, the installer is available in `dev`.

## Options

Defaults for a fresh installation:

| Option | Default |
| --- | --- |
| Enable Fake TLS | Yes |
| Update system packages | Yes |
| Configure firewall (UFW) | Yes |
| Block ping requests | Yes, with UFW |
| Enable Fail2Ban | Yes |
| Enable SSH hardening | No |
| Enable security updates | Yes |
| Remove unused APT packages and clear the package cache | Yes |

New UFW installations enable basic network hardening. Existing UFW rules and policies are preserved. If the firewall is disabled in the installer, configure access manually. Fail2Ban requires Universe on Ubuntu. SSH hardening limits login attempts and login time and prohibits empty passwords without changing enabled authentication methods.

Cleanup checks the APT removal plan and protects the running kernel and critical packages. Some unused packages may remain. Shell history and system logs are not cleared. Updates may require a manual reboot.

## Configuration

### Proxy settings

| Setting | Default |
| --- | --- |
| Listen address | `0.0.0.0` |
| TCP port | `1443` |
| DC → IP | `2:149.154.167.220`, `4:149.154.167.220` |
| Cloudflare Proxy / HTTP/2 | Enabled |
| Cloudflare Worker / custom domain | Disabled / not set |
| Secure transport | Enabled (upstream defaults) |
| Fake TLS | Enabled (`ee` secret) |
| Buffer / WS pool | 256 KiB / 4 |
| Secret | Random, persistent |

If you choose `Y` at `Enable Fake TLS`, enter an external HTTPS hostname without a scheme, port or path. It must resolve to public addresses outside this VPS and support TLS 1.3. The installer checks DNS and TLS from the VPS. Choose `N` to skip the hostname and use standard MTProto with a `dd` secret. Both modes use port `1443`. Fake TLS may help with protocol filtering, but does not guarantee access when an IP address or port is blocked. The upstream proxy forwards unauthenticated TLS connections to the selected hostname.

The service uses the original headless proxy without modifying its transport logic. The public IPv4 address is detected locally when possible; IP lookup services may be queried otherwise. If the IP cannot be determined, replace `SERVER_IP` in the link with your VPS public address. Upstream automatically refreshes its Cloudflare domain list and may use external fallback services, including its own HTTP fallback on TLS timeouts.

## Recovery

If an interrupted installation from `dev` has saved progress, run as `root`:

```bash
bash -c 's=$(curl -fsSL --proto =https --proto-redir =https --connect-timeout 15 --max-time 120 https://raw.githubusercontent.com/itsplaqlv/tg-ws-guard/dev/bootstrap.sh) && [[ -n $s ]] && bash -n <<<"$s" && bash -s -- --dev --resume <<<"$s"'
```

The secret and Fake TLS mode (including its hostname) are retained. Select the remaining options again. Defaults may differ from a fresh installation. Selecting No does not undo changes already made. Damaged or conflicting configurations may require manual repair.

Diagnostic logs: `/var/log/tg-ws-guard/`. Service logs:

```bash
systemctl status tg-ws-proxy.service
journalctl -u tg-ws-proxy.service
```

The installer checks the local listener and service, not end-to-end Telegram connectivity. Actual access depends on the network and provider; Russian VPS operation behind TSPU is not yet verified.

## Components

- TG WS Proxy [v1.12.0](https://github.com/Flowseal/tg-ws-proxy/releases/tag/v1.12.0), pinned source commit.
- Python virtual environment and headless dependencies from upstream's Dockerfile.
- systemd service with a dedicated dynamic user and protected persistent credentials.

APT security updates do not upgrade upstream source or Python packages in the virtual environment. Existing proxy installations are not automatically upgraded.

## License

[MIT](LICENSE) for the installer, retaining TG Web Guard's copyright notice. TG WS Proxy retains its [MIT license](https://github.com/Flowseal/tg-ws-proxy/blob/v1.12.0/LICENSE).
