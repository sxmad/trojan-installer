# trojan-installer

[简体中文](README.zh-CN.md) · [English](README.md)

## Install

Use x86_64 Debian or Ubuntu with systemd. Point the domain’s A record at the VM. Allow TCP 80 for certificate issuance and renewal and the selected ports (TCP 443) in both cloud and host firewalls.

Choose one command. Replace the domain, email and example passwords. Keep the space after `--`.

**Install Trojan on TCP 443**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- trojan.example.com you@example.com
```

**Use TCP 8443 and import existing passwords**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- trojan.example.com you@example.com --port 8443 --add-pass "001234,abc789"
```

Remove `--port 8443` to import passwords on the default port. To install both protocols, use the [unified installer](https://github.com/sxmad/mofatizi-installer).

## Passwords and QR codes

Each new service generates its own 16-character random password. Use `--add-pass "001234,abc789"` to keep old passwords too (6–128 letters, digits or `._-`, leading zeros preserved). Arguments may appear in shell history. Alternatively, use `--password-file /root/passwords.txt` with one entry per line and mode `600`.

**Append passwords without duplicates or replacing existing ones**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- add-password --add-pass "xyz789,abc123"
```

**Refresh all Shadowrocket links and QR codes**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- passwords
```

- **Trojan** saves links in `/root/trojan-DOMAIN.txt`. To replace or remove passwords, edit the `password` string array in `/etc/trojan/server.json` and run `sudo systemctl restart trojan`.

Links and QR codes use only the configured hostname as the node label (e.g. `hk0.mofatizi.com`). Each user has a separate PNG. Refresh the exports after manual edits.

## Checks and maintenance

**Check local services, listeners, authentication and outbound forwarding**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/mofatizi-installer/main/install.sh | sudo bash -s -- check trojan
```

**Check whether a phone reaches the Trojan web page by scanning the code within 60 seconds**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/mofatizi-installer/main/install.sh | sudo bash -s -- check trojan --phone
```

The checks above use the unified installer. To restart or update the core, replace `status` below with `restart` or `update`.

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- status
```

**Move Trojan to TCP 443, keeping passwords and certificates**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- set-port --port 443
```

Allow the new port first. Use `--port 443` to restore the default. A running service restarts when its port changes. Update the client port or scan the new QR code.

## Reinstall

Omit password options on reinstall to reuse managed passwords. Explicit credentials replace the list. Repeat any custom port and `--acme-webroot` options.

**Reinstall on the default port**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- install --domain trojan.example.com --email you@example.com --port 443 --yes
```

## Uninstall

**Save any passwords you need first.** Removal deletes the service and configuration and leaves DNS and firewall rules unchanged.

- Trojan deletes installer backups and current-domain exports.

**Remove Trojan only**

```bash
curl -fsSL https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh | sudo bash -s -- uninstall --yes
```

Append `--keep-credentials` to keep existing exports and backups.

<details>
<summary>More details · Certificates, options, migration and troubleshooting</summary>

### Download before installing

Alternatively, save the script for inspection and later management:

```bash
sudo -i
curl -fL --proto '=https' --tlsv1.2 \
  https://raw.githubusercontent.com/sxmad/trojan-installer/main/install.sh \
  -o /root/trojan-install.sh
bash /root/trojan-install.sh install \
  --domain trojan.example.com \
  --email you@example.com
```

For 8443:

```bash
bash /root/trojan-install.sh install \
  --domain trojan.example.com \
  --email you@example.com \
  --port 8443
```

The installer installs dependencies, selects an official stable release and verifies its SHA256, obtains a certificate, creates systemd services, and prints connection details after local HTTPS and SOCKS egress tests pass. It does not change cloud/host firewall rules or reboot the VM.

## GCP and coexistence with HY2

| Purpose | Required inbound port |
|---|---|
| Default Trojan listener | TCP 443 |
| Trojan with `--port 8443` | TCP 8443 |
| Certificate issuance and future renewal, with either listener | TCP 80 |
| Existing HY2 | Keep its rules, UDP 443 by default. Older deployments may also use TCP 443 |

Both the GCP VPC firewall and any host firewall must permit the appropriate traffic. Match the VM's VPC and target network tag/service account. TCP 80 must be reachable by public ACME validators, not just your own client IP. Trojan does not need public UDP 8443. Do not expose the loopback fallback port 18080.

If a legacy HY2 server also occupies TCP 443, use Trojan `--port 8443` and allow TCP 80. Prefer a separate Trojan hostname such as `trojan.example.com`. This script does not stop or modify HY2.

HTTP-01 always validates on public TCP 80; changing the proxy port cannot move that challenge to 8443. If another web server owns TCP 80, use `--acme-webroot DIR` after configuring its challenge route; without this option the installer stops before changing the proxy. DNS-01 is not implemented. Changing ports alone does not guarantee better performance or reliability.

Requirements:

- x86_64 Debian 12/13 or Ubuntu LTS with systemd and access to package mirrors, GitHub releases, ACME and Google.
- An A record pointing directly to the VM; no Cloudflare orange-cloud proxy. This installer listens on IPv4 only and rejects AAAA records.
- A static external IPv4. Choose region and machine size from actual ISP routes, peak-hour loss and concurrent demand, rather than geographic distance alone.

## Options

| Option | Behavior |
|---|---|
| `--domain DOMAIN` | No default; prompt if missing. |
| `--email EMAIL` | No default; prompt for the ACME account email if missing. |
| `--port PORT` | Default 443; integer 1–65535, except 80 reserved for HTTP-01 and 18080 for fallback. Used consistently in config, URI, QR and self-tests. |
| `--no-bbr` | Skip BBR setup; leave existing settings unchanged, including already enabled BBR. |
| `--password-stdin` | Read 6–128 characters using letters, digits, `.`, `_`, `-`; also generate 16 random hexadecimal characters. |
| `--version VERSION` | Default `latest` queries the official latest stable release. An explicit `vX.Y.Z`, such as `v1.16.0`, is also accepted. Prereleases are rejected. |
| `--no-page` | Skip the `asdfq` index while retaining fallback service and proxy tests. |
| `--yes` / `-y` | Skip the existing-install overwrite prompt. |
| `--keep-credentials` | Preserve URI, QR and config backups during uninstall. |
| `--help` | Show usage. |

With `--password-stdin`, missing identity values are read from `/dev/tty` rather than consuming the password pipe; absence of a terminal stops installation.

### Core versions and download verification

As of 2026-10-18, the official Trojan-GFW latest stable release is still **v1.16.0 (released 2020-06-10)**. `latest` queries that project's stable release; it does not switch to Xray, sing-box or another Trojan implementation, and does not schedule background core updates.

- By default the installer queries the GitHub Releases API. Network or rate-limit failures stop with a retry message instead of silently selecting another version.
- Explicit `--version v1.16.0` skips the metadata query, but downloading still requires access to GitHub.
- v1.16.0 uses the built-in verified SHA256. Other stable releases must provide the expected Linux amd64 asset and a GitHub SHA256 digest. Missing hashes or checksum mismatches stop installation before the downloaded binary is executed.

## BBR: attempted by default, optional

Trojan's outer transport is TCP. The installer tries to load the stock `tcp_bbr` module, applies `fq + bbr`, and persists it in `/etc/sysctl.d/99-trojan-installer-bbr.conf`. It does not install a kernel or third-party tuning scripts and requires no reboot. Unsupported kernels continue unchanged; failed application attempts to restore previous settings. An unmanaged file at the same path is not overwritten.

BBR may improve throughput and queueing delay on some high-latency or lossy paths; there is no fixed speed multiplier. It cannot fix outages, blocked IPs or expired certificates. These are system TCP defaults affecting other new TCP connections, not HY2's QUIC BBR or necessarily BBRv3. Changing the default qdisc does not replace existing NIC queues.

Add `--no-bbr` to the installation arguments to preserve current settings. In the one-command example, place it before the closing single quote. Inspect defaults and actual connections:

```bash
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
ss -tin
```

## Certificate renewal

`trojan-cert-renew.timer` checks daily and uses `lego --http renew --days 30` when renewal is due. It validates expiry, hostname and key matching, then deploys the files and sends `SIGUSR1` through `systemctl reload`. Trojan is not stopped or restarted: existing sessions keep their SSL context while new connections use the new certificate.

ACME failures or invalid new certificates leave deployed certificates intact. If issuance succeeds but copying or reload fails, the next run retries deployment even though the cached certificate is already fresh. A stopped Trojan remains stopped. Persistent failures still require attention; retries are not a guarantee of uninterrupted public connectivity.

```bash
systemctl list-timers trojan-cert-renew.timer
journalctl -u trojan-cert-renew.service --no-pager
# Run the same check manually; fresh, deployed certificates are not reissued.
systemctl start trojan-cert-renew.service
```

Reinstallation and binary updates still restart services and can interrupt existing connections. The no-stop behavior applies to scheduled renewal.

## Shadowrocket and self-tests

Success prints `trojan://password@domain:port?peer=domain&allowInsecure=0#domain`, a terminal QR and `/root/trojan-domain.{txt,png}` (mode 600). Confirm type Trojan, the selected port, Peer/SNI equal to the domain, and certificate verification enabled.

Checks cover config parsing, the systemd main process owning the listener, local HTTPS fallback and Google `generate_204` returning 204 through a temporary Trojan client. The Python fallback binds only to `127.0.0.1:18080`; Trojan provides external TLS. Application UDP can be carried by Trojan while its client-to-server outer transport remains TCP/TLS.

Local success does not prove the client-to-GCP public route works. Test Shadowrocket on the actual client network, including peak-hour YouTube playback and sustained transfers.

## Management and migration

The following commands use `/root/trojan-install.sh` saved by the download-first method. If you used one-command installation, save the script using the download command above before running management operations.

```bash
bash /root/trojan-install.sh status
bash /root/trojan-install.sh restart
bash /root/trojan-install.sh update
```

`update` queries the latest stable release, then backs up and replaces the core while preserving config, password and listener port. Running services restart; stopped services remain stopped. Use `bash /root/trojan-install.sh update --version v1.16.0` to select a version explicitly. **It does not update the installer itself or regenerate installed renewal scripts. Without a newer upstream release, the core version stays the same.**

To migrate an old TLS-ALPN-01 installation, first allow TCP 80, download the revised installer and run `install` again (with `--port 8443` if needed). Reinstallation backs up the config. Still-valid lego certificates are reused and subsequently renewed by the new HTTP-01 timer. Failed installs attempt to restore previous config and service state.

## Long-running operation and memory

**Do not schedule daily/weekly restarts by default.** The installer exits after setup; the long-running processes are Trojan and its small local HTTP fallback. Restarting a healthy proxy disconnects active sessions and does not fix a memory leak. The daily certificate timer reloads certificates without restarting Trojan.

Both generated services use `Restart=on-failure` with `RestartSec=2s`. systemd can recover an exited/crashed process, subject to the host's start-rate limits. This does not detect a process that is still running but hung, or guarantee recovery while the VM is out of memory. Manual `systemctl stop` is respected.

There is no evidence from this installer review that every server needs scheduled restarts, and **no claim that the core is leak-free**. The upstream [v1.16.0 memory report](https://github.com/trojan-gfw/trojan/issues/625) concerns router NAT/client mode with P2P traffic; it is not proof that this VM's server mode has the same problem. The old core and bundled dependencies remain a maintenance concern; see [Core maintenance limitation](#core-maintenance-limitation).

Record samples under similar traffic and after quiet periods over 24–72 hours. A high RSS value after a busy period alone is not proof of a leak; repeated growth at comparable load, falling available RAM, and OOM events warrant investigation. Read-only checks:

```bash
date -Is
systemctl show trojan.service \
  -p ActiveState -p SubState -p MainPID -p NRestarts \
  -p MemoryCurrent -p TasksCurrent -p Restart -p RestartUSec
proxy_pid=$(systemctl show trojan.service -p MainPID --value)
if [[ "$proxy_pid" =~ ^[1-9][0-9]*$ ]]; then
  ps -p "$proxy_pid" -o pid,etime,rss,%mem,%cpu,comm
fi
free -h
journalctl -k -b --since '24 hours ago' \
  --grep 'Out of memory|oom-kill|Killed process' --no-pager
journalctl --disk-usage
df -h / /var/log
```

`rss` is KiB for the main process. `MemoryCurrent` is cgroup memory in bytes and can include more than process RSS; it may be unavailable if memory accounting is disabled. Inspect `trojan-fallback.service` separately if needed. Journal/disk growth is a separate issue from a proxy heap leak; the installer uses the host's journald retention policy.

If memory keeps growing, save the version, workload, PID/uptime, samples and redacted logs before restarting. Prefer a maintained core/fix or enough VM memory for legitimate load. Restart the affected service only as a temporary mitigation, accepting interrupted connections. Neither a hard memory limit nor restarting before OOM repairs a leak; an arbitrary low limit can cause outages. This repository does not impose a fixed memory ceiling or install periodic restart jobs. Local functional tests do not replace a multi-day test on your VM.

## Coexistence and unified installation

The [unified installer](https://github.com/sxmad/mofatizi-installer) offers `1: all`, `2: trojan`, `3: hysteria2`, supports separate domains/ports/password files, and preserves existing configurations unless `--reinstall` is explicitly supplied.

Trojan TCP 443 can coexist with Hysteria UDP 443 or UDP 8443. The updated Hysteria installer uses HTTP-01 on TCP 80 and enables no extra TCP HTTPS page by default. The two installers/renewal jobs serialize certificate work using `/run/lock/trojan-cert-renew.lock`, retaining compatibility with legacy Trojan renewal jobs. Do not delete that shared lock while either protocol is operating. Each protocol owns its own certificate, credentials and service; uninstalling one leaves the other intact.

Older Hysteria deployments may still use TCP 443 for TLS-ALPN and their HTTPS page. Adding Trojan on TCP 8443 works alongside that setup. If the requested TCP port is occupied, the installer stops with a diagnostic; it does not stop Hysteria to take its port. Explicitly migrating/reinstalling legacy Hysteria with the same domain, UDP port and password can free TCP 443, with a brief Hysteria interruption.

### Preserve a password when moving VMs

Keep the original domain/SNI, TCP port and password; point the domain A record to the new VM and obtain a valid certificate there. Clients configured with the domain normally do not need editing. DNS caches and existing connections mean this is not a zero-interruption move. Allow TCP 80 and the selected Trojan port on the new VM.

## Troubleshooting

If HTTP-01 reports `Fetching http://...: Timeout during connect` or `Connection refused`, check the **exact hostname passed to `--domain`** against the VM's public IP, then check public inbound **TCP 80** in both the GCP and host firewalls. A working installation on another VM does not prove that this VM's VPC and firewall target tags match. The `https-server` tag alone does not allow TCP 80, and allowing TCP 8443 or UDP 443 does not allow HTTP-01. Revision `2026-10-18.3` stops on these errors with actionable diagnostics; fix connectivity before rerunning the install command. Keep TCP 80 allowed for renewal.

`Could not find solver for: tls-alpn-01` followed by `use http-01 solver` is informational: this installer deliberately uses HTTP-01. The temporary TCP 80 listener exists only during issuance/renewal, so a refused connection after the installer has exited does not by itself prove a firewall problem.

| Symptom | Check |
|---|---|
| ACME timeout / connection refused | A/AAAA, CAA, public TCP 80, firewall target, domain proxy and another process owning 80. |
| Trojan port occupied | Inspect `ss -ltnp`; select `--port 8443` if appropriate. Other services are not stopped for you. |
| Service active but phone has no Internet | TCP 443/8443, rule target, password, Peer/SNI, certificate validation, Shadowrocket routing and another client network. |
| HTTPS works but proxy fails | The page only validates TLS fallback; check proxy authentication and config. |
| Renewal failure | Read the renewal journal and fix TCP 80/DNS. Avoid repeated forced requests that may hit CA limits. |
| BBR unavailable | Inspect `sysctl net.ipv4.tcp_available_congestion_control` and `sysctl net.ipv4.tcp_congestion_control`. Unsupported kernels retain defaults. |
| "Only v1.16.0 is supported" without selecting a version | An older installer leaked the OS `VERSION` variable. Download revision `2026-10-18.2` or newer from `main`; the fixed `714d541...` URL always returns the older script. |
| Official version query failed | Check GitHub API connectivity and rate limits; retry or explicitly add `--version v1.16.0`. |

```bash
journalctl -b -u trojan.service --since '10 minutes ago' --no-pager
ss -H -ltnp 'sport = :8443'
```

New server configs use error-level logging to avoid recording passwords or hashes. Previous logs may contain credentials. Do not share raw logs.

## Uninstall with a local script

```bash
bash /root/trojan-install.sh uninstall
```

Removes installer-managed services, config, certificates, lego data, static files and installer-created user. Removes its BBR config and attempts to restore original TCP settings. Generated URI, QR and backups are removed unless `--keep-credentials` is supplied. Packages, DNS, GCP/host firewalls and other services are not managed. Immediate uninstall/reinstall can hit certificate issuance limits.

## Core maintenance limitation

Currently `latest` still resolves to **Trojan-GFW v1.16.0**. The release dates to 2020 and the official Linux amd64 binary reports **OpenSSL 1.1.1g**. Supporting `latest` does not update dependencies in that old binary. A matching checksum verifies download consistency, and updating the system OpenSSL must not be assumed to update dependencies inside this prebuilt binary.

The Trojan protocol is also implemented by [Xray](https://xtls.github.io/config/inbounds/trojan.html) and [sing-box](https://sing-box.sagernet.org/configuration/inbound/trojan/). For new long-term deployments, prioritize evaluating maintained implementations and their stable releases. This repository still installs Trojan-GFW and does not yet migrate config or services to another core.

## Reproducible validation

```bash
bash tests/test_installer.sh
TROJAN_BIN=/path/to/trojan TEST_SERVER_PORT=8443 bash tests/test_local_proxy.sh
```

The first suite uses no host services/sysctl changes and covers Debian/Ubuntu installation preflight, OS version variable isolation, stable release metadata and SHA256 policy, ports, URI, BBR skip/load/failure recovery, and real certificate fixtures for successful renewal, wrong hostname/key, copy failure, reload retries and stopped services. The second uses the real Trojan binary and a local CA to test generated config, TLS on 8443, SOCKS forwarding, the new certificate, an existing stream surviving reload, and new connections afterwards. CI also tests the default TCP 443 listener.

These tests do not replace real-VM systemd, GCP firewall, public ACME and Shadowrocket validation, and do not measure cross-border performance.

References: [Trojan config](https://trojan-gfw.github.io/trojan/config.html) · [SIGUSR1 reload](https://trojan-gfw.github.io/trojan/usage.html) · [HTTP-01](https://letsencrypt.org/docs/challenge-types/#http-01-challenge) · [Google BBR](https://github.com/google/bbr) · [lego](https://go-acme.github.io/lego/)

## License

MIT

## Existing website on TCP 80

Older Trojan stacks may run Nginx/Apache on TCP 80. A different **proxy** port does not resolve this certificate challenge conflict. First identify the listener:

```bash
sudo ss -ltnp 'sport = :80'
```

Add `--acme-webroot /actual/website/root` to the install command only after the existing HTTP server serves `http://YOUR_DOMAIN/.well-known/acme-challenge/TOKEN` from `/actual/website/root/.well-known/acme-challenge/TOKEN`. The path must be an existing absolute directory; the installer does not guess `/var/www/html`, reconfigure a web server, or stop it. Public TCP 80 is still required. An existing virtual host can redirect or reject a new hostname, so an existing directory alone is insufficient.

This mode is saved in the generated renewal script. Keep that directory, HTTP route and permissions working for future renewal. Only new public challenge files/directories use readable permissions; existing website permissions are not changed. ACME account/private key storage remains private. `update` does not retrofit certificate options; reinstall to change certificate mode. Omit password options to keep the list on a managed installation.

See the [existing HTTP server and recovery guide](https://github.com/sxmad/mofatizi-installer#existing-http-server-on-port-80) for webroot setup and recovery after an incomplete install. Do not temporarily stop a web server merely to pass installation: unattended renewal would hit the same conflict later.

Additional regression test: `python3 tests/test_webroot.py`. It exercises issuance and renewal argument/permission handling through a real local HTTP server with a simulated CA client; public ACME still requires a deployment check.

</details>
