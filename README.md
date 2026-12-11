# Fedora Dual Box (`fedora-dual-box`)

Reproducible, 100% revertable rootful Podman deployment on **Fedora CoreOS** (or Fedora Atomic) providing two complementary containers with isolated `$HOME` directories, matching host UID/GID, `/mnt/host:rslave` host filesystem access, and on-demand startup:

1. **`fedora-shared-box` (Shared-PID, Toolbox-style):** Shares the host's PID, cgroup, network, and IPC namespaces (`--pid=host --cgroupns=host --net=host --ipc=host`) with Toolbox-style host file sync, **without** mounting host `$HOME` and exposing `/` at `/mnt/host`.
2. **`fedora-systemd-box` (Private-PID + `systemd`):** Runs its own PID 1 `/sbin/init` (`--pid=private --cgroupns=private --systemd=always --net=host --ipc=host`) so services, `systemctl --user`, and workloads like `snapd` run natively without preload shims.

---

## Container Comparison

| Feature | `fedora-shared-box` | `fedora-systemd-box` |
| :--- | :--- | :--- |
| **Containerfile** | [`containers/shared/Containerfile`](containers/shared/Containerfile) | [`containers/systemd/Containerfile`](containers/systemd/Containerfile) |
| **PID / Cgroup NS** | `--pid=host`, `--cgroupns=host` | `--pid=private`, `--cgroupns=private` |
| **Network / IPC NS** | `--net=host`, `--ipc=host` | `--net=host`, `--ipc=host` |
| **Init / PID 1** | Host `systemd` (via `container-init`) | Container `/sbin/init` (`systemd`) |
| **`systemd` / `systemctl`** | Not installed (Toolbox-style; use host or `flatpak-spawn --host` for host units) | Stock `/usr/bin/systemctl` -> targets **container** `systemd` |
| **Host Root Mount** | `/:/mnt/host:rslave` | `/:/mnt/host:rslave` |
| **`$HOME`** | Isolated in container overlay (UID/GID match host) | Isolated in container overlay (UID/GID match host) |
| **Host Runtime Dir** | `/run/user/<uid>` (`rw,rslave`) | `/run/host-user/<uid>` (`rw,rslave`); `/run/user/<uid>` owned by container `systemd-logind` |
| **Lifecycle** | `--restart=no` (auto-starts on `enter-shared`) | `--restart=no` (auto-starts on `enter-systemd`) |

---

## CoreOS Notes & Design Details

- **No `snapd` or `LD_PRELOAD` shim:** Neither container preinstalls `snapd` or `snap-container-shim.so`. Installing `snapd` inside `fedora-systemd-box` (`sudo dnf install snapd`) runs against the container's own PID 1 `systemd`, private cgroup tree, and `squashfuse` (host `selinuxfs` is masked container-locally so `snapd` never passes host-unknown `snappy_snap_t` mount contexts).
- **Systemd 262+ directory quotas on OverlayFS:** On Fedora 45, `systemd` units using `StateDirectory=`, `CacheDirectory=`, or `LogsDirectory=` fail with `238/STATE_DIRECTORY` (`ENODEV`) on `overlayfs`. `fedora-systemd-box` backs `/var/lib`, `/var/cache`, and `/var/log` with Podman named volumes on host storage (populated from the image and cleaned up by `revert.sh`).
- **`firewalld` & `--net=host`:** Because both containers share the host network namespace, host `firewalld` rules govern open ports. Do **not** start a second `firewalld` daemon inside `fedora-systemd-box`.
- **DNS (`systemd-resolved`):** Both containers use `--dns=none --no-hosts` and sync `/etc/resolv.conf`, `/etc/hosts`, `/etc/host.conf`, and `/etc/localtime` from `/mnt/host/etc/` at startup.
- **SELinux (`--security-opt label=disable`):** Both containers disable SELinux label separation (matching Toolbox) and keep lightweight RPM SELinux stubs (`load_policy`, `fixfiles`, `semodule`, `%__transaction_selinux %{nil}`) so container `dnf` transactions never alter host kernel SELinux policy or relabel `/mnt/host`.
- **Host Portal / Session Wrappers:** [`flatpak-spawn`](files/common/usr/local/bin/flatpak-spawn), [`xdg-open`](files/common/usr/local/bin/xdg-open), and [`host-env`](scripts/host/host-env.sh) bridge host D-Bus / Wayland sockets (including `/run/host-user/<uid>` in `fedora-systemd-box`) when an active user session exists on the host, and degrade cleanly on headless CoreOS hosts.
- **Clean Reboot Shutdown:** [`fedora-dual-box-shutdown.service`](files/host/etc/systemd/system/fedora-dual-box-shutdown.service) and `libpod-conmon-.scope.d` drop-ins stop both containers before `conmon` scope teardown to avoid Podman's 45s reboot hang.

---

## Quickstart

### 1. Deploy Both Containers (On-Demand Mode)
```bash
sudo ./setup.sh -u "$USER"
```
Both containers default to `--restart=no` and are stopped at the end of setup so they run strictly on demand. Pass `--start` to leave them running immediately after setup.

### 2. Enter & Manage Containers (No `sudo` Required)
```bash
enter-shared                 # Auto-start & enter shared-PID container
enter-systemd                # Auto-start & enter private-PID systemd container
enter-dual-box --status      # Show status of both containers
enter-dual-box --stop        # Stop both containers cleanly
enter-shared --stop          # Stop only shared-PID container
enter-systemd --stop         # Stop only private-PID systemd container
```

### 3. Verification Test Suite
```bash
sudo ./tests/run-tests.sh                  # Non-destructive integration tests
sudo ./tests/run-tests.sh --all            # Include stop/auto-start on-demand tests
sudo ./tests/run-tests.sh --with-revert    # Opt-in destructive revert -> setup roundtrip
```

### 4. Optional Extras (`extra/`)
- **Shared Homebrew (`extra/setup-homebrew.sh`):** Stores Homebrew in a Podman volume (`linuxbrew`, never installed on the host) and mounts it into both containers at `/home/linuxbrew/.linuxbrew` via `/etc/dual-box-mounts` and `/etc/dual-box-path`:
  ```bash
  sudo ./extra/setup-homebrew.sh --apply
  sudo ./extra/setup-homebrew.sh --status
  sudo ./extra/setup-homebrew.sh --revert   # pass --keep-volume to preserve brews
  ```

### 5. 100% Host Revert
```bash
sudo ./revert.sh
```
Pass `--keep-image` to preserve the built Podman images for faster redeployment.
