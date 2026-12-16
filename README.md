# nix-eac

A one-click NixOS module for preparing an EAC v2-ready gaming specialisation.

Basic Secure Boot setup is a prerequisite that this module does not handle; everything else is configured automatically.

## What it does

- **Signed kernel & bootloader**: Uses the CachyOS-signed EAC kernel (`linux-cachyos-eac`), signed `systemd-boot`, and CachyOS EAC CA key.
- **Automatic CA enrollment**: Checks `sbctl list-enrolled-keys` first and skips enrollment if the CachyOS EAC CA is already in `db` (sbctl itself does not deduplicate). Otherwise it installs the CA into sbctl's custom `db` certificate directory and runs `sbctl enroll-keys --append --partial db --custom --ignore-immutable`, matching the CachyOS EAC guide. sbctl signs the update with your KEK, so it works while Secure Boot is enabled (leaving `PK` and `KEK` untouched).
- **Bootloader-aware setup** (never enables a second NixOS bootloader):
  - **When `systemd-boot` is the host bootloader**: Replaces `systemd.package` with the CachyOS-signed `systemd-boot` and exposes the `eac-gaming` specialisation directly in the boot menu.
  - **For any other bootloader (GRUB, Limine, etc.)**: Keeps the host bootloader untouched, copies the signed `systemd-boot`, EAC kernel, initrd, and loader entry to the ESP (`/EFI/cachyos-eac` and `/loader/entries/nix-eac.conf`), registers a UEFI boot entry (`CachyOS EAC`), and creates a trampoline `eac-gaming` specialisation in the host bootloader menu. Instead of booting the full host system, that specialisation boots a minimal initramfs that sets `BootNext` to the signed `systemd-boot` EFI entry and immediately reboots into the EAC system. You can also trigger this directly from the running system with `sudo nix-eac-boot`.
- **NVIDIA support**: Automatically detects whether the host uses NVIDIA and selects the matching CachyOS-signed NVIDIA kernel module (open by default, or `legacy_580`).
- **Epic EAC service compatibility**: Configures `nix-ld`, `polkit`/`pkexec`, and `/usr` tmpfiles directories required by Epic's Easy Anti-Cheat installer and service.
- **Epic Games Launcher (Flatpak)**: Enables Flatpak and XDG desktop portals, installs the Epic Games Launcher from Flathub, and grants it write access to `~/Games`.

## Usage

Add the flake input and import the module in your NixOS configuration:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nix-eac.url = "github:your-user/nix-eac";
  };

  outputs = { nixpkgs, nix-eac, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        nix-eac.nixosModules.default
        {
          nix-eac.enable = true;
        }
      ];
    };
  };
}
```

## Options

| Option | Default | Description |
| --- | --- | --- |
| `nix-eac.enable` | `false` | Enable the EAC v2 gaming specialisation. |
| `nix-eac.nvidia-driver.enable` | `null` (auto) | Install the CachyOS-signed NVIDIA module. Follows `services.xserver.videoDrivers` when `null`. |
| `nix-eac.nvidia-driver.open` | `true` | Use the open NVIDIA module (Turing / RTX 20+). Set to `false` for Maxwell/Pascal/Volta (`legacy_580`). |
| `nix-eac.service.enable` | `true` | Enable NixOS compatibility settings for Epic's EAC service. |
| `nix-eac.launcher.enable` | `true` | Enable Flatpak and install the Epic Games Launcher with `~/Games` access. |
| `nix-eac.launcher.appId` | `"com.epicgames.launcher"` | Flatpak application ID for the Epic Games Launcher. |
| `nix-eac.entryLabel` | `"CachyOS EAC"` | UEFI firmware boot entry label for the signed `systemd-boot` (chainload mode). |
| `nix-eac.esp.disk` | `null` (auto) | ESP disk path (e.g. `"/dev/nvme0n1"`), auto-detected from the mounted ESP when `null`. |
| `nix-eac.esp.part` | `null` (auto) | ESP partition number (e.g. `"1"`), auto-detected when `null`. |
| `nix-eac.manageLoaderConf` | `true` | Write `$esp/loader/loader.conf` in chainload mode. Disable if another `systemd-boot` installation shares the ESP. |

### AI disclosure
AI was heavily used for code generation, it handled most of the coding.
It was not fully vibe coded though. the development was iterative and i was always there supervising, testing and reviewing changes.

Theres some stuff i have not tested yet(like nix configuration using lanzaboote or systemd as i don't use them)
