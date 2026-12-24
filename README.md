# Disposable macOS runners

Self-hosted GitHub Actions runners for Apple silicon Macs where every job gets a fresh macOS VM, and all of the job's traffic leaves through a SOCKS5 proxy that the job cannot turn off.

- **One VM per job.** Each VM is a copy-on-write clone of a golden image, registered with GitHub for exactly one job and then deleted. A replacement is usually ready in under a minute.
- **No route to your network.** The VM's only network card is a socket to `vmgate`, a small userspace gateway on the host. It forwards TCP and DNS through the proxy and refuses private address ranges.
- **No secrets in the VM.** The GitHub token and the proxy credentials stay on the host.
- **No desktop login.** Two system services run under a separate non-admin account.

```mermaid
flowchart LR
  subgraph Mac
    S[runner-slot] -->|clone, boot, delete| V[Disposable VM]
    V <-->|Ethernet frames over a socket| G[vmgate]
  end
  S -->|register runner| GH[GitHub]
  G -->|TCP and DNS only| P[SOCKS5 proxy] --> I[Internet]
  G -. refused .-> L[Home network]
```

## Requirements

- An Apple silicon Mac on macOS 15 or later, with [Homebrew](https://brew.sh) and an administrator account. It was developed on an M1 Max with 64 GB, macOS 27.0.1 and Tart 2.43.0.
- About 250 GB of free disk space. The image alone is a download of 140 GB or more.
- A SOCKS5 proxy that supports `CONNECT`. For a WireGuard VPN, [wireproxy](https://github.com/windtf/wireproxy) provides one.
- Permission to register runners on a repository or organization.

macOS runs at most two macOS VMs at a time, so one Mac handles two jobs at once.

## Install

1. Create a [fine-grained token](https://github.com/settings/personal-access-tokens/new) with a single permission:
   - for one repository: repository permission **Administration, read and write**
   - for an organization: organization permission **Self-hosted runners, read and write**
2. Run the installer. It asks for a password for the new `ci` account, the proxy URL and the token.

   ```bash
   sudo ./setup.sh --repo OWNER/NAME
   ```

   Use `--org OWNER --runner-group ID` for an organization, and `--help` for the VM size and other options.

The installer:

1. Installs [Tart](https://github.com/openai/tart) and Go with Homebrew.
2. Creates the `ci` account and turns off system sleep.
3. Builds `vmgate` and writes `/Users/ci/studio-ci/config.json`.
4. Downloads the VM image and updates the Actions runner in it.
5. Boots a VM and runs ten checks on it, including that your router and this Mac are out of reach.
6. Starts the services.

It is safe to run again. Existing accounts, tokens, settings and images are kept.

## Use

```yaml
permissions:
  contents: read
jobs:
  build:
    runs-on: [self-hosted, macOS, ARM64, studio-vm]
    timeout-minutes: 60
```

`examples/studio-smoke.yml` is a workflow that shows the job's internet address and checks that its VM is new.

## Public repositories

[GitHub advises against](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) self-hosted runners on public repositories, because a pull request can run any code on them. This project narrows that risk but does not remove it. An escape from the VM would give an attacker the `ci` account, including the GitHub token, and an approved job can misuse your proxy for as long as it runs.

Before you connect a public repository:

- In Settings, Actions, General, choose **Require approval for all external contributors**, and test it with a pull request from an outside account.
- Read the diff before approving, above all changes under `.github/workflows/`.
- Never build pull request code under `pull_request_target`, and never pass secrets to it.
- Keep the token limited to the one permission above.
- Keep the `ci` account out of your own files: `chmod 700` your home folder.
- Make sure the proxy stops working when its VPN drops. If it falls back to your normal connection, jobs use your home address, and `vmgate` cannot tell.
- Install macOS updates.

The host's own calls to `api.github.com`, and the runner download while the golden image is built, do not go through the proxy.

## Operate

| Task | How |
| --- | --- |
| Watch a slot | `sudo tail -f /Users/ci/studio-ci/logs/slot-1.log` |
| See what a job connected to | `/Users/ci/studio-ci/logs/slot-<n>/<runner>.net.log` |
| Stop a slot | `sudo launchctl bootout system/local.studio-ci.slot1` |
| Start a slot | `sudo launchctl bootstrap system /Library/LaunchDaemons/local.studio-ci.slot1.plist` |
| Change settings | Edit `/Users/ci/studio-ci/config.json`, then stop and start both slots |
| Replace the token | Overwrite `/Users/ci/studio-ci/github-token`; no restart needed |
| Test again | Run `setup.sh` again |
| Remove | `sudo ./uninstall.sh` |

The Actions runner in the golden image is refreshed every seven days. A new Xcode or macOS needs a new upstream image: `sudo -u ci -H tart delete runner-golden`, then run `setup.sh` again.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `HTTP 403` when registering | The token has read access only, or does not cover the repository |
| The runner registers but stays offline, and its `.net.log` shows `down=0` for `*.actions.githubusercontent.com` | The VPN behind the proxy drops full-size packets. Lower the MTU of the proxy host's network card to the tunnel's (often 1420), or clamp the TCP segment size on the router. |
| `proxy unreachable`, or the self-test fails on HTTPS | Test the proxy alone: `sudo -u ci -H /Users/ci/studio-ci/bin/vmgate -proxy URL -check github.com -dns 1.1.1.1:53` |
| `tart run exited during boot` | The login keychain is locked, or two VMs are already running. The `.vm.log` next to the job's log has the reason. |
| `only N GB free` | Free disk space, or lower `min_free_gb` |

macOS only starts a VM when the account has an unlocked login keychain. The installer creates one with an empty password, following [Tart's instructions](https://github.com/openai/tart/blob/main/docs/faq.md), which warn that a future macOS may stop accepting this. It holds no secrets.

## Limits

- TCP and DNS only: no UDP, no IPv6, no ping. QUIC falls back to TCP.
- `microsocks` drops connections that are closed in one direction first, which a few programs rely on. Dante handles them.
- The one-time runner configuration is visible to other local users of the Mac while a job runs.

## Tests

`vmgate` and `runner-slot` have Linux test rigs that use a network namespace as the VM and stand-ins for Tart and GitHub:

```bash
docker build -t studio-ci-tests -f tests/Dockerfile .
docker run --rm --privileged studio-ci-tests
```
