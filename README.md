# TG WS GUARD

**English** · [Русский](README.ru.md)

Install [TG WS Proxy](https://github.com/Flowseal/tg-ws-proxy) with optional server protection. Based on [TG Web Guard v1.0](https://github.com/itsplaqlv/tg-web-guard/tree/v1.0).

## Requirements

- Clean, dedicated VPS running Debian 12+ or Ubuntu 22.04+ (x86_64, systemd).
- Root access via SSH and a public IPv4 address (or forwarded TCP port).
- At least 2 GiB free disk space on `/` and 768 MiB on an executable `/var/tmp` or `/tmp`. Recommended: 1 GiB RAM plus swap.
- Access to APT repositories, GitHub and PyPI for installation.
- Allow SSH and TCP 1443 in the provider firewall. TCP 1443 must be free. No domain or TLS certificate is required.

## Installation

> [!IMPORTANT]
> Development version. The repository is private and no stable release is available yet. Download the `dev` branch while signed in to GitHub, extract it, and transfer the files to your VPS. Review the scripts before running them.

Connect via SSH as `root`, enter the extracted directory, and run:

```bash
bash bootstrap.sh
```

1. Select the options. Enter `Y` for yes, `N` for no, or press Enter to accept the default.
2. Enter `Y` at `Proceed` to start the installation.
3. If enabling a new firewall, keep the current SSH session open. Open a second SSH connection and confirm `Second SSH session connected` within 3 minutes, only after it succeeds.
4. Save the private proxy link and open it in Telegram. Check the connection from another network.

The `main` branch is reserved for stable releases; development takes place in `dev`.

## Options

Defaults for a fresh installation:

| Option | Default |
| --- | --- |
| Update system packages | Yes |
| Configure firewall (UFW) | Yes |
| Block ping requests | Yes, with UFW |
| Enable Fail2Ban | Yes |
| Enable SSH hardening | No |
| Enable security updates | Yes |
| Remove unused APT packages and clear the package cache | Yes |

New UFW installations enable basic network hardening. Existing UFW rules and policies are preserved. If the firewall is disabled in the installer, configure access manually. Fail2Ban requires Universe on Ubuntu. SSH hardening limits login attempts and login time and prohibits empty passwords without changing enabled authentication methods.

Cleanup checks the APT removal plan and protects the running kernel and critical packages. Some unused packages may remain. Shell history and system logs are not cleared. Updates may require a manual reboot.

## Proxy settings

| Setting | Default |
| --- | --- |
| Listen address | `0.0.0.0` |
| TCP port | `1443` |
| DC → IP | `2:149.154.167.220`, `4:149.154.167.220` |
| Cloudflare Proxy / HTTP/2 | Enabled |
| Cloudflare Worker / custom domain | Disabled / not set |
| Secure transport | Enabled (upstream defaults) |
| Fake TLS | Disabled |
| Buffer / WS pool | 256 KiB / 4 |
| Secret | Random, persistent |

The service uses the original headless proxy without modifying its transport logic. The public IPv4 address is detected locally when possible; IP lookup services may be queried otherwise. If the IP cannot be determined, replace `SERVER_IP` in the link with your VPS public address. Upstream automatically refreshes its Cloudflare domain list and may use external fallback services, including its own HTTP fallback on TLS timeouts.

## Recovery

If an interrupted installation has saved progress, run from the same directory as `root`:

```bash
bash bootstrap.sh --resume
```

The secret is retained. Select the options again. Defaults may differ from a fresh installation. Selecting No does not undo changes already made. Damaged or conflicting configurations may require manual repair.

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
