# Disposable macOS runners

Self-hosted GitHub Actions runners for Apple silicon Macs where every job gets a fresh macOS VM, and all of the job's traffic leaves through a SOCKS5 proxy that the job cannot turn off.

- **One VM per job.** Each VM is a copy-on-write clone of a golden image and is deleted after its job.
- **No VM while idle.** A VM boots when a job arrives, which takes about half a minute. Until then the runner only needs about 100 MB of memory.
- **Set up like any other runner.** You paste the token from GitHub's "New self-hosted runner" page once. No API token with admin rights is needed.
- **No route to your network.** The VM's only network card is a socket to `vmgate`, a small userspace gateway on the host. It forwards TCP and DNS through the proxy and refuses private address ranges.
- **No credentials in the VM.** The runner's registration and the proxy credentials stay on the host. The VM only gets the job itself, including the secrets that job uses.
- **No desktop login.** Two system services run under a separate non-admin account.

```mermaid
flowchart LR
  subgraph Mac
    L1[Runner.Listener] -->|job| S[worker-shim]
    S -->|job| V[Runner.Worker in a disposable VM]
    V <-->|Ethernet frames over a socket| G[vmgate]
  end
  GH[GitHub] -->|job| L1
  G -->|TCP and DNS only| P[SOCKS5 proxy] --> I[Internet]
  G -. refused .-> L[Home network]
```

GitHub's runner consists of two programs. `Runner.Listener` holds the registration and waits for jobs, `Runner.Worker` runs one job. The listener starts the worker and sends it the job over a pipe. Here the listener runs on the Mac, and `worker-shim`, installed in the worker's place, passes that pipe to the real worker in a fresh VM. `runner-slot` boots and deletes the VMs and supervises the rest.

## Requirements

- An Apple silicon Mac on macOS 15 or later, with [Homebrew](https://brew.sh) and an administrator account. It was developed on an M1 Max with 64 GB, macOS 27.0.1 and Tart 2.43.0.
- About 250 GB of free disk space. The image alone is a download of 140 GB or more.
- A SOCKS5 proxy that supports `CONNECT`. For a WireGuard VPN, [wireproxy](https://github.com/windtf/wireproxy) provides one.
- Permission to register runners on a repository or organization.

macOS runs at most two macOS VMs at a time, so one Mac handles two jobs at once. With `--slots 1` it handles one.

## Install

```bash
sudo ./setup.sh --repo OWNER/NAME
```

It first asks for a password for the new `ci` account and for the proxy URL. At the end it prints the address of the repository's **New self-hosted runner** page and asks for the token shown there. Copy only the token. The commands on that page would install a runner that executes jobs directly on your Mac.

With the GitHub CLI you can get the same token without the page:

```bash
gh api -X POST repos/OWNER/NAME/actions/runners/registration-token --jq .token
```

Use `--org OWNER --runner-group NAME` for an organization, and `--help` for the VM size and other options. If you set up several Macs for the same repository, give each its own `--name`.

The installer:

1. Installs [Tart](https://github.com/openai/tart) and Go with Homebrew.
2. Creates the `ci` account and turns off system sleep.
3. Builds `vmgate` and writes `/Users/ci/studio-ci/config.json`.
4. Downloads the VM image and updates the Actions runner in it.
5. Boots a VM and runs ten checks on it, including that your router and this Mac are out of reach.
6. Registers one runner per slot and starts the services.

It is safe to run again. Existing accounts, registrations, settings and images are kept.

## Use

```yaml
permissions:
  contents: read
jobs:
  build:
    runs-on: [self-hosted, macOS, ARM64, studio-vm]
    timeout-minutes: 60
```

A job shows as running on GitHub while its VM boots, for about half a minute. The runner is offline for a few seconds after each job. Jobs that arrive in that time stay queued on GitHub.

Once after every start of the service and every image update, a VM boots without a job. This proves that the image works before the runner accepts anything.

`examples/studio-smoke.yml` is a workflow that shows the job's internet address and checks that its VM is new.

## Public repositories

[GitHub advises against](https://docs.github.com/en/actions/how-tos/manage-runners/self-hosted-runners/manage-access) self-hosted runners on public repositories, because a pull request can run any code on them. This project narrows that risk but does not remove it. An escape from the VM would give an attacker the `ci` account. With it they could pose as your runners and receive later jobs, including their secrets. An approved job can also misuse your proxy for as long as it runs.

Before you connect a public repository:

- In Settings, Actions, General, choose **Require approval for all external contributors**, and test it with a pull request from an outside account.
- Read the diff before approving, above all changes under `.github/workflows/`.
- Never build pull request code under `pull_request_target`, and never pass secrets to it.
- Keep the `ci` account out of your own files: `chmod 700` your home folder.
- Make sure the proxy stops working when its VPN drops. If it falls back to your normal connection, jobs use your home address, and `vmgate` cannot tell.
- Install macOS updates.

The listener's connection to GitHub, and the runner download while the golden image is built, do not go through the proxy.

## Runner updates

GitHub stops giving jobs to a runner that is [more than 63 days behind](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) a new release. Updates arrive through the golden image: every seven days `runner-slot` installs the newest runner in it, and copies the listener from there to the Mac, so both halves always have the same version. The registration is kept.

| If | Then |
| --- | --- |
| A new release no longer accepts jobs from `worker-shim`, or drops the listener's `--once` option | The new image is discarded, the current one stays in use, and the build is tried again every six hours |
| GitHub pushes an update to the listener | A macOS sandbox stops it from replacing its own files. The image is refreshed instead |
| GitHub retires the installed version | The image is refreshed at once, and the listener returns with the new version |
| A new listener no longer starts `worker-shim` | One job fails. The runner then waits before it takes another, up to five minutes, so other jobs stay queued |

The pipe between listener and worker is internal to GitHub's runner, so a release may change it, although none has since the first one in 2019. If one does, pin the last good version with `"runner_version": "2.339.1"` in `config.json`, and rebuild the image with `sudo -u ci -H tart delete runner-golden` and `setup.sh`. That leaves up to 63 days for a fix.

## Single-use registrations instead

`setup.sh --api-token` uses only GitHub's documented API. Every VM registers as its own runner that disappears after one job, and the whole runner is inside the VM. For that the Mac keeps a [fine-grained token](https://github.com/settings/personal-access-tokens/new) with repository permission **Administration, read and write**, or organization permission **Self-hosted runners, read and write**. It is the more powerful credential to lose, and it expires. The token is stored in `/Users/ci/studio-ci/github-token`, which you can overwrite without a restart.

In this mode the runner is inside the VM, so every slot keeps a VM running and its memory in use even without a job.

To switch an existing installation, change `auth` in `config.json` to `{"type": "registered"}` or `{"type": "pat", "token_path": "~/studio-ci/github-token"}` and run `setup.sh` again.

## Operate

| Task | How |
| --- | --- |
| Watch a slot | `sudo tail -f /Users/ci/studio-ci/logs/slot-1.log` |
| See what a job connected to | `/Users/ci/studio-ci/logs/slot-<n>/<VM start time>.net.log` |
| Stop a slot | `sudo launchctl bootout system/local.studio-ci.slot1` |
| Start a slot | `sudo launchctl bootstrap system /Library/LaunchDaemons/local.studio-ci.slot1.plist` |
| Change settings | Edit `/Users/ci/studio-ci/config.json`, then stop and start both slots |
| Register again, or for another repository | Edit `config.json` if needed, then `sudo ./setup.sh --register-again` |
| Test again | Run `setup.sh` again |
| Remove | `sudo ./uninstall.sh` |

A new Xcode or macOS needs a new upstream image: `sudo -u ci -H tart delete runner-golden`, then run `setup.sh` again.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `registration failed` | The registration token is more than an hour old, or belongs to another repository |
| `listener exited with code 1` again and again | GitHub no longer knows the runner, for example because it was removed in the settings or offline for weeks. Run `setup.sh --register-again`. |
| `HTTP 403` with `--api-token` | The token has read access only, or does not cover the repository |
| The self-test fails on the GitHub Actions servers, or jobs hang or fail to start and the `.net.log` shows `down=0` for `*.actions.githubusercontent.com` | The VPN behind the proxy drops full-size packets. Lower the MTU of the proxy host's network card to the tunnel's (often 1420), or clamp the TCP segment size on the router. |
| `proxy unreachable`, or the self-test fails on `api.github.com` | Test the proxy alone: `sudo -u ci -H /Users/ci/studio-ci/bin/vmgate -proxy URL -check github.com -dns 1.1.1.1:53` |
| `tart run exited during boot` | The login keychain is locked, or two VMs are already running. The `.vm.log` next to the job's log has the reason. |
| `only N GB free` | Free disk space, or lower `min_free_gb` |

macOS only starts a VM when the account has an unlocked login keychain. The installer creates one with an empty password, following [Tart's instructions](https://github.com/openai/tart/blob/main/docs/faq.md), which warn that a future macOS may stop accepting this. It holds no secrets.

## Limits

- TCP and DNS only: no UDP, no IPv6, no ping. QUIC falls back to TCP.
- The official `microsocks` drops connections that are closed in one direction first, which a few programs rely on. [This branch](https://github.com/mrexodia/microsocks/tree/half-close) fixes that. Dante handles them too, but stopped answering in our tests after repeated bursts of 100 connections.
- With `--api-token`, the one-time runner configuration is visible to other local users of the Mac while a job runs.

## Tests

`vmgate` and `runner-slot` have Linux test rigs that use a network namespace as the VM and stand-ins for Tart, GitHub and its listener:

```bash
docker build -t studio-ci-tests -f tests/Dockerfile .
docker run --rm --privileged studio-ci-tests
```

## License

[Boost Software License 1.0](LICENSE)
