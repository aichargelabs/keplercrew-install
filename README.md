# KeplerCrew

Autonomous engineering cockpit by aichargelabs. This repository hosts the
KeplerCrew client installers. A valid license key is required — downloads are
license-gated; the installer scripts themselves are public.

## Install

### Windows (PowerShell)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/install.ps1)"
```

The installer prompts for your license key (input hidden). To run unattended:

```powershell
$env:KEPLER_LICENSE_KEY = "<your license key>"
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/install.ps1)"
```

### macOS / Linux

```sh
curl -fsSL https://get.keplercrew.com/install.sh | sh
```

## Beta channel

The beta installer selects the newest published stable or beta release with a
bundle for your OS/arch. Stable install commands are unchanged.

Windows (PowerShell):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/beta/install.ps1)"
```

macOS / Linux:

```sh
curl -fsSL https://get.keplercrew.com/beta/install.sh | sh
```

The installer records the selected channel in `channel.txt`. By default,
`KEPLER_CHANNEL=beta` selects from stable and beta releases. Set
`KEPLER_CHANNEL=stable` to select stable releases only.

To return to stable, rerun the beta installer with stable-only selection and
`KEPLER_FORCE=1`.

Windows (PowerShell):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "$env:KEPLER_CHANNEL='stable'; $env:KEPLER_FORCE=1; iex (irm https://get.keplercrew.com/beta/install.ps1)"
```

macOS / Linux:

```sh
curl -fsSL https://get.keplercrew.com/beta/install.sh | KEPLER_CHANNEL=stable KEPLER_FORCE=1 sh
```

## Updating

Re-run the same install command to update in place:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/install.ps1)"
```

On macOS/Linux, re-run the installer to update in place:

```sh
curl -fsSL https://get.keplercrew.com/install.sh | sh
```

On Windows, `kepler update` in a terminal does the same (8.6.17 and later).

To force a reinstall even when already on the latest version, set `KEPLER_FORCE=1`.

## Changing the license key

Re-run the install command. It shows that a working key is saved: press Enter to use it,
or paste a new one. Without an answer it goes on with the saved key after 60 seconds. When the saved key has expired or no longer works, the installer says
why and asks for a new key. You can also change the key in the app under Settings > License.

Without a terminal the saved key is used; set `KEPLER_LICENSE_KEY` to install with another
key. Set `KEPLER_KEEP_KEY=1` to keep a working key without being asked.

## Licence terms

After your licence key is checked, and before anything is downloaded, the installer shows the
[KeplerCrew Licence Terms v1.0](https://get.keplercrew.com/terms/v1/) of AICHARGE LABS PRIVATE LIMITED.
Type `I AGREE` to accept, or `V` to read the full text in the terminal. Any other answer stops the
install and nothing is installed. For unattended installs set `KEPLER_ACCEPT_TERMS=v1`.

The acceptance is saved next to your key in `licenses/terms-acceptance.json` and recorded with
AiChargeLabs. Updates do not ask again until the terms change.

## Options (environment variables)

| Variable | Effect |
| --- | --- |
| `KEPLER_LICENSE_KEY` | License key (skips the prompt; stored key is reused on update) |
| `KEPLER_VERSION` | Pin a version, e.g. `1.0.0` (default: latest release with a bundle for your OS/arch) |
| `KEPLER_DRY_RUN=1` | Resolve and print the release without downloading |
| `KEPLER_INSTALL_DIR` | Install directory (default: `%LOCALAPPDATA%\Programs\KeplerCrew` on Windows, `~/.local/share/keplercrew` on Unix) |
| `KEPLER_NO_LAUNCH=1` | Install without launching |
| `KEPLER_ACCEPT_TERMS=v1` | Accept the [KeplerCrew Licence Terms v1.0](https://get.keplercrew.com/terms/v1/) without a prompt (unattended installs) |
| `KEPLER_FORCE=1` | Reinstall even when already on the resolved version |
| `KEPLER_FORCE_RUNNING=1` | Update or uninstall even while runs are live |
| `KEPLER_PROGRESS_FILE` | Path of the progress file the in-app updater reads (one JSON object per install stage) |

## What the installer does

- Validates your license key before downloading anything.
- Downloads the latest bundle for your OS/arch that your license is entitled to, over HTTPS.
- Verifies the SHA256 checksum against the release metadata.
- Extracts to a per-user directory — no administrator access required.
- Stores your license key locally with user-only file permissions.
- Does not install telemetry.

## Getting a license

KeplerCrew is licensed software. For a trial or purchase, contact
support@aichargelabs.com or visit [keplercrew.com](https://keplercrew.com).

## Uninstall

### Windows (PowerShell)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "iex (irm https://get.keplercrew.com/uninstall.ps1)"
```

### macOS / Linux

```sh
curl -fsSL https://get.keplercrew.com/uninstall.sh | sh
```

The uninstaller stops the app, **frees your license seat** so the same key can be
activated on another machine, removes the `kepler` command from your PATH, and
deletes the install directory. Your projects and history in
`%USERPROFILE%\.kepler-trial` (`~/.kepler-trial` on macOS/Linux) are **kept** — a
later reinstall picks them up again.

Do not simply delete the install folder: the license seat stays activated on a
machine that no longer exists, and the next install with that key can be refused.
If that has already happened, email support@aichargelabs.com to release it.

| Variable | Effect |
| --- | --- |
| `KEPLER_PURGE=1` | Also delete your local data (projects, cycles, logs) |
| `KEPLER_KEEP_LICENSE=1` | Keep the seat activated (reinstalling on this same machine) |
| `KEPLER_YES=1` | Skip the confirmation prompt (unattended) |
| `KEPLER_INSTALL_DIR` | Uninstall from a non-default install directory |

KeplerCrew is developed by aichargelabs.

Installers refuse to update Kepler from inside a Kepler task, or while live runs are active. Let the runs finish first, or override the live-run check with `--force` (PowerShell: `-Force`) or with `KEPLER_FORCE_RUNNING=1`. A piped one-liner takes no argument, so use `curl -fsSL https://get.keplercrew.com/install.sh | sh -s -- --force`, or set `KEPLER_FORCE_RUNNING=1`. The inside-task guard has no override.
