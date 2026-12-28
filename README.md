# Containerised Nitrokey 3 firmware updates

Update the firmware of a Nitrokey 3 (e.g. 3C NFC) from an immutable Linux
desktop (tested on **Fedora Kinoite**) without installing Python tooling on the
host, and without exposing the host to the update tool's dependencies.

Everything runs in a short-lived, hardened, rootless Podman container. The
firmware image is baked into the container at build time, so the flash itself
runs **completely offline**.

> **Disclaimer — use at your own risk.** This README is an account of what
> worked on one specific machine, published for information only. Nothing is
> granted, guaranteed or warranted: not fitness for purpose, not completeness,
> not correctness, not that a firmware update will succeed or that the device
> will survive it. If you follow these steps, you do so **at your own risk and
> on your own responsibility** — including for any damage to your Nitrokey, your
> data or your system. No support is offered, and there is no affiliation with
> Nitrokey GmbH.

> **Verified by a human.** Every step in this README was reviewed and tested on
> a real Nitrokey 3C NFC before publication — the build, the four-step update
> flow, the troubleshooting entries, and the udev/symlink setup. Nothing here is
> untested or speculative.

---

## Repository contents

| File | Purpose |
|---|---|
| `Containerfile` | Builds the `nitropy` image (pinned Alpine base, pinned pynitrokey, baked firmware, non-root user) |
| `42-nitrokey-symlink.rules` | Local drop-in: stable `/dev/nitrokey` symlinks for firmware and bootloader modes |
| `README.md` | This file |

The upstream Nitrokey udev rules (`41-nitrokey.rules`) are **not** vendored here —
install them from the original repository:
https://github.com/Nitrokey/nitrokey-udev-rules

## Design at a glance

- **Base image** pinned by digest (`alpine:3.25.1@sha256:…`) → immutable, auditable.
- **pynitrokey** pinned to an exact version (`0.15.1`), installed via `pipx`.
- **Firmware** downloaded at **build time** (`nitropy nk3 fetch-update`), checksummed,
  and renamed to `/firmware/nk3.zip` in the image → runtime needs no network and no volume mounts.
- **Non-root** runtime user whose UID is baked in at build time via
  `--build-arg UID=$(id -u)`, paired with `--userns=keep-id` so the container
  identity matches the host user that the udev `uaccess` ACL grants.
- **Runtime hardening**: `--network=none`, `--read-only`, `--tmpfs /tmp`,
  `--cap-drop=all`, `--security-opt no-new-privileges`, default seccomp profile,
  default SELinux `container_t` domain.
- **Stable device path**: a udev drop-in creates `/dev/nitrokey` (and
  `/dev/nitrokey-firmware` / `/dev/nitrokey-bootloader`) symlinks pointing at the
  current hidraw node, so the `podman run` command never hardcodes `hidrawN`.
- **Two container runs per update**: one to read the version and reboot the key
  into bootloader mode, one to flash. A container's `/dev` is frozen at start, so
  the mandatory bootloader re-enumeration has to happen *between* runs.
- **Trust chain**: the firmware image is signature-verified by nitropy *and* by the
  device bootloader; the top-level pynitrokey wheel is immutable on PyPI
  (fixed filename, provenance-attested upload).

## Host preparation

### 1. Install the udev rules

```bash
# Upstream uaccess rules
curl -L -o 41-nitrokey.rules \
  https://raw.githubusercontent.com/Nitrokey/nitrokey-udev-rules/main/41-nitrokey.rules
sudo cp 41-nitrokey.rules /etc/udev/rules.d/41-nitrokey.rules

# Local symlink drop-in (this repository)
sudo cp 42-nitrokey-symlink.rules /etc/udev/rules.d/

sudo udevadm control --reload        # only needed if the rule files are new or changed
```
Then plug in the Nitrokey — or, if it is already plugged in, replay the event: `sudo udevadm trigger --subsystem-match=hidraw --action=add`.

> **Target directory:** `/etc/udev/rules.d/` — *not* `/etc/udev/`. A rules file in
> the wrong directory is silently ignored. Files must be world-readable (`0644`).

### 2. Verify the stable symlink and the ACL:

```bash
ls -l /etc/udev/rules.d/ | grep -i nitrokey  # both files present, mode -rw-r--r--
ls -l /dev/nitrokey /dev/nitrokey-*          # /dev/nitrokey -> hidrawN
getfacl /dev/hidrawN                         # expect: user:<you>:rw-
```

> `41-nitrokey.rules` must keep a prefix below 73 (upstream requirement) — `42-…`
> is evaluated after `41-…` and well before udev's `73-seat-late.rules`.
> Check upstream releases (https://github.com/Nitrokey/nitrokey-udev-rules/releases)
> for updated device IDs and re-download when a new version appears.

#### Fallback: no symlink rule installed

If you prefer not to install `42-nitrokey-symlink.rules`, resolve the concrete
node fresh before each run instead of passing the shell glob directly. **Note:**
`--device /dev/hidraw*` fails with `Error: parsing reference "/dev/hidraw1":
invalid reference format` — the glob expands to multiple words, so all but the
first become positional arguments and podman interprets them as the image
reference. Use one flag per node:

```bash
DEV_ARGS=()
for d in /dev/hidraw*; do DEV_ARGS+=(--device "$d"); done
podman run --rm -it --userns=keep-id "${DEV_ARGS[@]}" --device /dev/bus/usb \
  --cap-drop=all --security-opt no-new-privileges \
  --read-only --tmpfs /tmp:size=64m --network=none \
  localhost/nitropy:latest nk3 update /firmware/nk3.zip
```

### 3. Allow containers to use the device (SELinux)

On Fedora-family systems, `container_t` is denied access to device nodes labelled
`usb_device_t`:

```bash
sudo setsebool container_use_devices 1
```

> This boolean is **not** persisted (`-P` not used) — it resets on reboot.
> Re-apply it in the session before flashing. `getsebool container_use_devices`
> shows the current state.

## Build

```bash
podman build --build-arg UID=$(id -u) -t localhost/nitropy:latest .
```

- `--build-arg UID=$(id -u)` makes the non-root user's UID match your host user's
  UID — required for `--userns=keep-id` to align with the uaccess ACL. The
  Containerfile defaults to `1000` if you omit it.
- Network is needed **once**, at build time (for the pip index and for
  `fetch-update`).

Check the firmware checksum recorded in the build log (`sha256sum` output of
`nk3.zip`) — it is your audit trail for what was flashed.

## Run

Set the common flags once:

```bash
RUN="podman run --rm -it --userns=keep-id \
  --device /dev/nitrokey --device /dev/bus/usb \
  --cap-drop=all --security-opt no-new-privileges \
  --read-only --tmpfs /tmp:size=64m --network=none \
  localhost/nitropy:latest"
```

### Step 1 — Check the current firmware version

```bash
$RUN nk3 version # → v1.9.0 (or whatever is installed)
```

It is the "current state" that nitropy can no longer check once the key is in bootloader mode (see step 3).

### Step 2 — Reboot the key into bootloader mode

```bash
$RUN nk3 reboot --bootloader
```

- When prompted, **touch the Nitrokey**.
- The key disconnects and re-enumerates as the bootloader (`20a0:42dd`) on a
  **new hidraw node**. The step's container exits; a fresh container is needed
  afterwards — `/dev/nitrokey` now resolves to the new (bootloader) node.
- Confirm on the host:

  ```bash
  lsusb | grep -i 20a0                          # expect 20a0:42dd
  ls -l /dev/nitrokey /dev/nitrokey-bootloader  # → /dev/hidrawN (number may stay the same)
  ```

  Both links must resolve to the **same** hidraw node.

  Don't be confused by the vendor strings: `lsusb` and sysfs show **NXP
  Semiconductor** in bootloader mode (the LPC55 MCU vendor named in the USB
  descriptor) and **Clay Logic** in firmware mode (the holder of vendor ID
  `20a0`). The product IDs `42b2` / `42dd` are the authoritative check.
- With `41-nitrokey.rules` installed in `/etc/udev/rules.d/`, the bootloader node
  automatically gets the `uaccess` ACL:

  ```bash
  getfacl "$(readlink -f /dev/nitrokey)"        # expect: user:<you>:rw-
  ```

- Optional check that nitropy sees the bootloader (the same enumeration the
  flash will use):

  ```bash
  $RUN nk3 list   # → /dev/hidrawN: Nitrokey 3 Bootloader (LPC55) <UUID>
  ```

- **Fallback — only if that ACL is missing:**

  ```bash
  DEV=$(readlink -f /dev/nitrokey)
  p=$(readlink -f "/sys/class/hidraw/$(basename "$DEV")/device")
  while [ ! -f "$p/busnum" ]; do p=$(dirname "$p"); done     # → USB device dir
  USB_NODE=$(printf '/dev/bus/usb/%03d/%03d' "$(cat "$p/busnum")" "$(cat "$p/devnum")")

  sudo setfacl -m u:<you>:rw "$DEV" "$USB_NODE"
  ```

  The ACL lives on the real node; the symlink does not change that. If you end
  up needing this, it usually means the rule file is misplaced or unreadable —
  see the troubleshooting table. Re-apply after any replug or reboot of the key.

### Step 3 — Flash the baked firmware (offline, from bootloader)

```bash
$RUN nk3 update --ignore-warning update-from-bootloader /firmware/nk3.zip
```

- `--ignore-warning update-from-bootloader` is required: in bootloader mode
  nitropy cannot read the current firmware version and normally aborts with a
  warning. You have already read the version in step 1 and reviewed the release
  notes — that is the human check the warning asks for.
- Confirm the prompts and **do not unplug the key** during the flash.

#### Why the bootloader step is separate

`nk3 update` can reboot the key into bootloader by itself, but the running
container's `/dev` is frozen at start: when the key re-enumerates mid-run, the
container no longer sees it and the update aborts. Splitting the reboot into its
own container run (step 2) is the reliable path — the container that flashes is
started *after* the bootloader node exists.

*(If the key is already in bootloader mode — e.g. left over from a previous
session — skip step 2, check the ACL, go straight to step 3.)*

#### The 98 % stop (expected, harmless)

At the end of the flash, nitropy reboots the device into firmware mode and then
tries to reconnect/verify. The device re-enumerates on a new node that the
running container cannot see (its `/dev` is frozen), so the command typically
ends with:

```
Critical error: No Nitrokey 3 device found
```

**This is not a failure.** The write itself finished before that step (the
progress bar reaches 100 %, then the `Finalize upgrade` phase runs). The device
is now running the new firmware — confirm the version and run the self-test
from a **fresh** container:

```bash
$RUN nk3 version      # expect the new version, e.g. v2.0.0
```

### Step 4 — Verify the device

After the flash, run the full device self-test:

```bash
$RUN nk3 test
```

All tests should pass (the command reports the number of passed tests and the
firmware version).

## Maintenance

| Change | What to do |
|---|---|
| New pynitrokey release | bump `ARG PYNITROKEY_VERSION=…`, rebuild |
| New Alpine release | `podman pull` the new digest, update the `FROM` line, rebuild |
| New firmware | rebuild — `fetch-update` pulls the latest stable; record the new SHA-256 |
| New upstream udev rules | re-download `41-nitrokey.rules` from the Nitrokey repository; `42-nitrokey-symlink.rules` stays local |
| Different host UID | just build with `--build-arg UID=$(id -u)` (default is 1000) |
| Rebooted the host | re-apply host preparation step 3 (`setsebool container_use_devices 1`) |

Three deliberate, auditable changes; nothing moves implicitly.



---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `getfacl` shows no `user:<you>` entry (firmware **or** bootloader) | Most common: `41-nitrokey.rules` is missing or in the wrong directory. It belongs in `/etc/udev/rules.d/` (not `/etc/udev/`), mode `0644`. Check with `ls -l /etc/udev/rules.d/ \| grep -i nitrokey` and `udevadm test "$(udevadm info -q path -n /dev/hidrawN)" 2>&1 \| grep -Ei '41-nitrokey\|uaccess'` — the file must appear in the "Reading rules file" list |
| `udevadm test` doesn't list `41-nitrokey.rules` | The file isn't in `/etc/udev/rules.d/`, isn't world-readable, or lacks the `.rules` suffix. Then `sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=hidraw --action=change` |
| `TAGS=:seat:` with no `uaccess` | Same as above — no rule added the tag, so the uaccess builtin never ran |
| `Error: parsing reference "/dev/hidraw1": invalid reference format` | `--device /dev/hidraw*` expands to multiple words; use `--device /dev/nitrokey` (symlink rule) or the fallback above |
| `apk: no such package py3-pipx` | Alpine package name is **`pipx`** (the `py3-` prefix is for libraries) |
| `mv: can't rename 'firmware-*.sb2'` | Current firmware releases ship as **`.zip`** (`firmware-nk3-vX.Y.Z.zip`), not `.sb2` |
| Build: `sha256sum -c` "No such file" | `sha256sum -c` resolves paths relative to the **cwd** — run it from `/firmware` |
| `No Nitrokey 3 device found` | 1) `sudo setsebool container_use_devices 1` (resets on reboot!); 2) check `/etc/udev/rules.d/41-nitrokey.rules` and `getfacl`; 3) image built with matching UID (`--build-arg UID=$(id -u)`) |
| `The current state of the device cannot be checked as it is already in bootloader mode` | Expected in step 3 — pass `--ignore-warning update-from-bootloader` (after reading the version in step 1) |
| `SPSDKConnectionError()` on bootloader | ACL missing on the bootloader node → fallback `setfacl` in step 2 (and fix the rule file location) |
| `lsusb` shows *NXP Semiconductor* / *Clay Logic* instead of *Nitrokey* | Cosmetic USB descriptor strings — bootloader reports the LPC55 MCU vendor (NXP), firmware mode the vendor-ID holder (Clay Logic). Verify via `20a0:42dd` / `20a0:42b2` |
| `update` fails at 98 % with `No Nitrokey 3 device found` | Expected — device rebooted, container `/dev` is frozen. Verify with `nk3 version`, then step 4 (`nk3 test`) in a fresh container |
| `--device /dev/usb` → no such device | The path is `/dev/bus/usb` on Fedora systems (or omit it) |
| `/dev/nitrokey` missing after install | `sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=hidraw --action=add`, or replug the key |

---

## Caveats and limitations

- **Transitive Python dependencies are not pinned** — only the top-level
  pynitrokey wheel is version-pinned (and immutable on PyPI). This is a deliberate
  trade-off for a short-lived, offline, single-purpose container. For byte-exact
  reproducibility, switch to a hash-pinned lockfile
  (`pip-compile --generate-hashes` + `pip install --require-hashes`).
- **The baked firmware is frozen** — a new release needs a rebuild.
- The non-root user's UID is baked at build time via `--build-arg UID=$(id -u)`
  (default 1000); rebuild for a different host UID. `--userns=keep-id` maps your
  host UID into the container; without it the device ACL does not match and
  access fails.
- The symlink rule gives a **stable path**, not a stable node: the container's
  `/dev` is still frozen at start, and ACLs (uaccess / setfacl) still apply to
  the real `hidrawN`.
- The `container_use_devices` SELinux boolean is system-wide (all containers) and
  not persistent across reboots — see host preparation step 3.
- No affiliation with Nitrokey GmbH. The upstream udev rules are from the Nitrokey
  project (CC0-1.0), fetched from their repository rather than vendored here; the
  Containerfile and this README are provided as-is, without warranty.

---

## Credits / upstream

- pynitrokey: https://github.com/Nitrokey/pynitrokey
- Nitrokey 3 firmware: https://github.com/Nitrokey/nitrokey-3-firmware
- Nitrokey udev rules: https://github.com/Nitrokey/nitrokey-udev-rules
- Symlink discussion: https://github.com/Nitrokey/nitrokey-udev-rules/issues/13
- Installation guide: https://docs.nitrokey.com/software/nitropy/all-platforms/installation
- Firmware update guide: https://docs.nitrokey.com/nitrokeys/nitrokey3/firmware-update
