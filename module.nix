# nix-eac — EAC v2 gaming specialisation for NixOS.
#
# The EAC package definitions are copied into ./eac from
# xddxdd/nix-cachyos-kernel. This module owns the boot plumbing:
#   * parent system: CachyOS CA enrollment via sbctl.
#     - When the host already uses systemd-boot, systemd.package is replaced
#       with the CachyOS-signed systemd-boot and the eac-gaming specialisation
#       boots directly.
#     - For any other bootloader (GRUB, Limine, etc.), the parent copies the
#       signed systemd-boot, EAC kernel, initrd and loader entry to the ESP,
#       registers a UEFI boot entry, and exposes a trampoline eac-gaming
#       specialisation that boots a minimal initramfs which sets BootNext to
#       the signed systemd-boot entry and reboots.
#   * EAC system: CachyOS EAC kernel, optional NVIDIA driver, Epic EAC service
#     compatibility, and optional Epic Games Launcher Flatpak.
{
  config,
  lib,
  pkgs,
  extendModules,
  ...
}:
let
  cfg = config.nix-eac;
  eacPkgs = pkgs.callPackage ./eac { };
  eac = eacPkgs.linuxPackages-cachyos-eac;
  hostKernel = config.boot.kernelPackages.kernel;

  esp = config.boot.loader.efi.efiSysMountPoint;
  installDir = "${esp}/EFI/cachyos-eac";
  entryFile = "${esp}/loader/entries/nix-eac.conf";
  loaderConf = "${esp}/loader/loader.conf";

  signedBootloader = "${eacPkgs.systemd-boot-cachyos-signed}/systemd-bootx64.efi";
  cachyosCaDer = "${eacPkgs.cachyos-eac-signing-key}/cachyos-eac-ca.der";

  nvidiaEnabled =
    if cfg.nvidia-driver.enable == null then
      builtins.elem "nvidia" config.services.xserver.videoDrivers
    else
      cfg.nvidia-driver.enable;

  nvidiaPackage = eac.nvidiaPackages.${if cfg.nvidia-driver.open then "stable" else "legacy_580"};
  nvidiaModule = if cfg.nvidia-driver.open then nvidiaPackage.open else nvidiaPackage.mod;

  # The IOMMU kernel parameter is vendor-specific. Use the microcode option of
  # the host as a CPU vendor hint; on non-x86 there is no such parameter. When
  # the vendor is unknown on x86, pass both parameters; the kernel uses the
  # matching one.
  iommuParams =
    if !pkgs.stdenv.hostPlatform.isx86 then
      [ ]
    else if config.hardware.cpu.amd.updateMicrocode then
      [ "amd_iommu=on" ]
    else if config.hardware.cpu.intel.updateMicrocode then
      [ "intel_iommu=on" ]
    else
      [
        "amd_iommu=on"
        "intel_iommu=on"
      ];

  # The system already boots through systemd-boot. Then the signed loader can
  # simply replace it, as the upstream flake does, and no extra ESP copy is
  # needed.
  usesSystemdBoot =
    config.boot.loader.systemd-boot.enable
    && !config.boot.loader.grub.enable
    && !config.boot.loader.limine.enable
    && !config.boot.loader.generic-extlinux-compatible.enable;

  # Any other loader: keep it, and put the signed systemd-boot next to it.
  chainload = !usesSystemdBoot;

  # Copied from xddxdd/nix-cachyos-kernel (eac/modules/cachyos-eac.nix) and
  # (eac/modules/epic-eac.nix), without the bootloader part. This module owns
  # the boot path, so the EAC system only selects the kernel, drivers, and apps.
  eacKernelConfig = {
    boot.kernelPackages = eac;
    boot.zfs.package = lib.mkDefault eac.zfs_cachyos;

    hardware.nvidia = lib.mkIf nvidiaEnabled {
      open = lib.mkDefault cfg.nvidia-driver.open;
      branch = lib.mkDefault (if cfg.nvidia-driver.open then "stable" else "legacy_580");
    };
    services.xserver.videoDrivers = lib.mkIf nvidiaEnabled (lib.mkDefault [ "nvidia" ]);

    # Use security.lsm so NixOS generates a single lsm= parameter instead of
    # adding a second one next to the default.
    security.lsm = lib.mkForce [
      "landlock"
      "lockdown"
      "yama"
      "integrity"
      "bpf"
    ];

    boot.kernelParams = lib.mkAfter (
      [
        "lockdown=integrity"
        "iommu.passthrough=0"
      ]
      ++ iommuParams
      ++ [
        "module.sig_enforce=1"
        "sysctl.kernel.kexec_load_disabled=1"
      ]
    );
    boot.kernel.sysctl."kernel.kexec_load_disabled" = 1;

    # Do not activate across the signed and the normal kernel/driver stacks.
    system.switch.inhibitors.nix-eac =
      eac.kernel.modDirVersion
      + lib.optionalString nvidiaEnabled "-${nvidiaModule.pname}-${nvidiaModule.version}";
  };

  epicCompatConfig = lib.mkIf cfg.service.enable {
    programs.nix-ld.enable = lib.mkDefault true;
    security.polkit = {
      enable = lib.mkDefault true;
      enablePkexecWrapper = lib.mkDefault true;
    };

    systemd.tmpfiles.rules = [
      "d /usr/local/bin 0755 root root -"
      "d /usr/lib/systemd/system/sockets.target.d 0755 root root -"
    ];
  };

  launcherConfig = lib.mkIf cfg.launcher.enable {
    services.flatpak.enable = true;
    xdg.portal.enable = true;
    xdg.portal.extraPortals = lib.mkDefault [ pkgs.xdg-desktop-portal-gtk ];
    xdg.portal.config.common.default = lib.mkDefault "*";

    # nixpkgs' flatpak module has no package list, install the launcher
    # from Flathub once per generation change.
    systemd.services.flatpak-epic = {
      description = "Install the Epic Games Launcher from Flathub";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.flatpak}/bin/flatpak remote-add --system --if-not-exists flathub \
          https://dl.flathub.org/repo/flathub.flatpakrepo
        ${pkgs.flatpak}/bin/flatpak install --system --noninteractive \
          flathub ${lib.escapeShellArg cfg.launcher.appId}
      '';
    };

    # Flathub's launcher has no write access to ~/Games by default.
    systemd.user.services.flatpak-override-epic = {
      description = "Grant the Epic Games Launcher write access to ~/Games";
      wantedBy = [ "default.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        ${pkgs.flatpak}/bin/flatpak override --user \
          --filesystem="$HOME/Games" ${lib.escapeShellArg cfg.launcher.appId}
      '';
    };
  };

  eacSystemModule = {
    config = lib.mkMerge [
      eacKernelConfig
      epicCompatConfig
      launcherConfig
    ];
  };

  # In chainload mode, evaluate the EAC system separately so it is not listed
  # as a direct-boot entry in the host bootloader (GRUB, Limine, etc.). The
  # host bootloader instead gets a trampoline specialisation that sets BootNext
  # to the signed systemd-boot EFI entry and reboots.
  eacSystem = extendModules {
    modules = [
      { isSpecialisation = lib.mkForce true; }
      eacSystemModule
    ];
  };

  eacTargetConfig =
    if usesSystemdBoot then config.specialisation.eac-gaming.configuration else eacSystem.config;

  # Kernel command line of the EAC system, baked into the systemd-boot entry.
  kernelOptions = lib.concatStringsSep " " (
    [ "init=${eacTargetConfig.system.build.toplevel}/init" ] ++ eacTargetConfig.boot.kernelParams
  );

  entryConfFile = pkgs.writeText "nix-eac.conf" ''
    title NixOS EAC (nix-eac)
    linux /EFI/cachyos-eac/bzImage
    initrd /EFI/cachyos-eac/initrd
    options ${kernelOptions}
  '';

  loaderConfFile = pkgs.writeText "loader.conf" ''
    default nix-eac.conf
    timeout 0
    editor no
  '';

  efiEntry = pkgs.writeShellScriptBin "nix-eac-efi-entry" ''
    set -eu

    esp=${lib.escapeShellArg esp}
    label=${lib.escapeShellArg cfg.entryLabel}
    disk=${lib.escapeShellArg (if cfg.esp.disk == null then "" else cfg.esp.disk)}
    part=${lib.escapeShellArg (if cfg.esp.part == null then "" else cfg.esp.part)}

    if [ ! -d /sys/firmware/efi/efivars ] || [ ! -w /sys/firmware/efi/efivars ]; then
      echo "nix-eac: no writable UEFI variables, no firmware entry created" >&2
      exit 0
    fi

    if [ -z "$disk" ] || [ -z "$part" ]; then
      src=$(${pkgs.util-linux}/bin/findmnt -no SOURCE --target "$esp")
      src=$(${pkgs.coreutils}/bin/readlink -f "$src")
      if [ -z "$disk" ]; then
        pkname=$(${pkgs.util-linux}/bin/lsblk -no PKNAME "$src" | ${pkgs.coreutils}/bin/head -n 1)
        if [ -n "$pkname" ]; then
          disk="/dev/$pkname"
        fi
      fi
      if [ -z "$part" ]; then
        part=$(${pkgs.util-linux}/bin/lsblk -no PARTN "$src" | ${pkgs.coreutils}/bin/head -n 1)
      fi
    fi

    if [ -z "$disk" ] || [ -z "$part" ]; then
      echo "nix-eac: cannot read the ESP disk and partition for $esp" >&2
      echo "nix-eac: set nix-eac.esp.disk and nix-eac.esp.part" >&2
      exit 1
    fi

    find_entry() {
      ${pkgs.efibootmgr}/bin/efibootmgr | ${pkgs.gawk}/bin/awk -v label="$label" '
        /^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]/ {
          id = substr($0, 5, 4)
          line = $0
          sub(/^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][*]?[ \t]+/, "", line)
          tab = index(line, "\t")
          name = (tab > 0) ? substr(line, 1, tab - 1) : line
          sub(/[ \t]+$/, "", name)
          if (name == label) {
            print id
            exit
          }
        }'
    }

    entry=$(find_entry)
    if [ -z "$entry" ]; then
      ${pkgs.efibootmgr}/bin/efibootmgr --create-only \
        --disk "$disk" --part "$part" \
        --label "$label" \
        --loader '\EFI\cachyos-eac\systemd-bootx64.efi' >/dev/null
      entry=$(find_entry)
    fi

    if [ -z "$entry" ]; then
      echo "nix-eac: firmware entry was not created" >&2
      exit 1
    fi

    # Firmware such as ASUS ignores BootNext unless the entry is in BootOrder too.
    # Append only, so the normal default keeps the first place.
    order=$(${pkgs.efibootmgr}/bin/efibootmgr \
      | ${pkgs.gawk}/bin/awk '/^BootOrder:/ { sub(/^BootOrder: */, ""); print; exit }')
    case ",$order," in
      *",$entry,"*) ;;
      "")
        echo "nix-eac: BootOrder is empty, add the EAC entry manually" >&2
        ;;
      *)
        ${pkgs.efibootmgr}/bin/efibootmgr --bootorder "$order,$entry" >/dev/null
        ;;
    esac

    echo "$entry"
  '';

  bootScript = pkgs.writeShellScriptBin "nix-eac-boot" ''
    set -eu

    if [ "$(${pkgs.coreutils}/bin/id -u)" -ne 0 ]; then
      echo "nix-eac-boot: run this command as root" >&2
      exit 1
    fi

    entry=$(${efiEntry}/bin/nix-eac-efi-entry)

    ${pkgs.efibootmgr}/bin/efibootmgr --bootnext "$entry" >/dev/null
    echo "nix-eac: next boot goes to the CachyOS EAC systemd-boot (entry $entry)"
    ${pkgs.systemd}/bin/systemctl reboot
  '';

  enrollCa = pkgs.writeShellScriptBin "nix-eac-enroll-ca" ''
    set -eu

    if [ ! -d /sys/firmware/efi/efivars ] || [ ! -w /sys/firmware/efi/efivars ]; then
      echo "nix-eac: UEFI variables are not writable, skip CA enrollment" >&2
      exit 0
    fi

    state=/var/lib/nix-eac
    if [ -e "$state/ca-enrolled" ]; then
      exit 0
    fi

    # sbctl enroll-keys does not check what is already in db. Skip enrollment
    # when the CachyOS EAC CA is already present so we never append duplicates.
    if ${pkgs.sbctl}/bin/sbctl list-enrolled-keys \
      | ${pkgs.gawk}/bin/awk -v ca="CachyOS EAC CA" '
          /^DB:$/ { in_db = 1; next }
          /^[A-Za-z]+:$/ { in_db = 0; next }
          in_db {
            line = $0
            sub(/^[ \t]+/, "", line)
            sub(/[ \t]+$/, "", line)
            if (line == ca) found = 1
          }
          END { exit(found ? 0 : 1) }
        '
    then
      echo "nix-eac: CachyOS EAC CA is already enrolled, skipping" >&2
      ${pkgs.coreutils}/bin/mkdir -p "$state"
      ${pkgs.coreutils}/bin/touch "$state/ca-enrolled"
      exit 0
    fi

    # Same approach as the CachyOS EAC guide: drop the CA into sbctl's custom
    # db certificate directory and let sbctl append it to db. sbctl signs the
    # update with the enrolled KEK, so this works in User Mode with Secure
    # Boot enabled, and handles immutable efivars itself.
    keydir=/var/lib/sbctl/keys
    if [ -r /etc/sbctl/sbctl.conf ]; then
      configured=$(${pkgs.gawk}/bin/awk '/^[[:space:]]*keydir:/ { gsub(/["\047]/, "", $2); print $2; exit }' /etc/sbctl/sbctl.conf)
      if [ -n "$configured" ]; then
        keydir=$configured
      fi
    fi

    ${pkgs.coreutils}/bin/install -Dm644 ${cachyosCaDer} "$keydir/custom/db/cachyos-eac-ca.der"

    ${pkgs.coreutils}/bin/yes | ${pkgs.sbctl}/bin/sbctl enroll-keys \
      --append --partial db --custom --ignore-immutable

    ${pkgs.coreutils}/bin/mkdir -p "$state"
    ${pkgs.coreutils}/bin/touch "$state/ca-enrolled"
  '';

  # Copy the signed bootloader, the EAC kernel, initrd and loader entry to the
  # ESP. The normal loader is not touched and stays the default in BootOrder.
  placeBootloader = ''
    if [ -d /sys/firmware/efi ] && [ -d ${lib.escapeShellArg esp} ]; then
      dir=${lib.escapeShellArg installDir}
      ${pkgs.coreutils}/bin/install -d "$dir"

      ${pkgs.coreutils}/bin/install -Dm644 ${signedBootloader} "$dir/systemd-bootx64.efi"
      ${pkgs.coreutils}/bin/install -Dm644 ${eacTargetConfig.system.build.kernel}/bzImage "$dir/bzImage"
      ${pkgs.coreutils}/bin/install -Dm644 ${eacTargetConfig.system.build.initialRamdisk}/initrd "$dir/initrd"

      ${pkgs.coreutils}/bin/install -Dm644 ${entryConfFile} ${lib.escapeShellArg entryFile}
      ${lib.optionalString cfg.manageLoaderConf ''
        ${pkgs.coreutils}/bin/install -Dm644 ${loaderConfFile} ${lib.escapeShellArg loaderConf}
      ''}

      ${efiEntry}/bin/nix-eac-efi-entry
    fi
  '';

  # Minimal initramfs for the chainload trampoline. It runs as PID 1 straight
  # from the initrd, mounts efivarfs, sets BootNext to the signed systemd-boot
  # entry and reboots. It never mounts the root filesystem or starts systemd.
  trampolineInit = pkgs.writeScript "nix-eac-trampoline-init" ''
    #!/bin/busybox sh
    set -u
    export PATH=/bin

    /bin/busybox mkdir -p /proc /sys /dev
    /bin/busybox mount -t proc proc /proc
    /bin/busybox mount -t sysfs sysfs /sys
    /bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null || true

    # NixOS builds efivarfs as a module, so load it before mounting it. The
    # module is placed here by the initrd builder when the kernel has one.
    for mod in /lib/modules/${hostKernel.modDirVersion}/efivarfs.ko*; do
      if [ -e "$mod" ]; then
        /bin/busybox insmod "$mod" || echo "nix-eac: failed to load $mod" >&2
      fi
    done

    if ! /bin/busybox mount -t efivarfs efivarfs /sys/firmware/efi/efivars; then
      echo "nix-eac: cannot mount efivarfs" >&2
      /bin/busybox sleep 5
      /bin/busybox reboot -f
      while true; do /bin/busybox sleep 3600; done
    fi

    label=${lib.escapeShellArg cfg.entryLabel}
    entry=$(/bin/efibootmgr | /bin/busybox awk -v label="$label" '
      /^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]/ {
        id = substr($0, 5, 4)
        line = $0
        sub(/^Boot[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][*]?[ \t]+/, "", line)
        tab = index(line, "\t")
        name = (tab > 0) ? substr(line, 1, tab - 1) : line
        sub(/[ \t]+$/, "", name)
        if (name == label) {
          print id
          exit
        }
      }')

    if [ -z "$entry" ]; then
      echo "nix-eac: UEFI entry '$label' not found" >&2
      /bin/busybox sleep 5
      /bin/busybox reboot -f
      while true; do /bin/busybox sleep 3600; done
    fi

    echo "nix-eac: next boot goes to $label (entry $entry)"
    if ! /bin/efibootmgr --bootnext "$entry" >/dev/null; then
      echo "nix-eac: failed to set BootNext" >&2
      /bin/busybox sleep 5
    fi

    /bin/busybox sync
    /bin/busybox reboot -f
    echo b > /proc/sysrq-trigger
    while true; do /bin/busybox sleep 3600; done
  '';

  # Build the archive by hand instead of with makeInitrdNG: the latter changed
  # its argument handling between nixpkgs revisions (the optional `symlinks`
  # argument collides with the package of the same name), which breaks
  # evaluation on some nixpkgs versions. A static busybox plus the runtime
  # closure of efibootmgr is all the archive needs.
  trampolineInitrd = pkgs.runCommand "nix-eac-initrd" {
    nativeBuildInputs = [
      pkgs.cpio
      pkgs.gzip
    ];
    efibootmgrClosure = pkgs.closureInfo {
      rootPaths = [ pkgs.efibootmgr ];
    };
    kernelModules = hostKernel.modules;
    modDirVersion = hostKernel.modDirVersion;
  } ''
    mkdir -p root/bin root/nix/store
    install -m755 ${pkgs.pkgsStatic.busybox}/bin/busybox root/bin/busybox
    install -m755 ${trampolineInit} root/init

    while IFS= read -r path; do
      mkdir -p "root$(dirname "$path")"
      cp -a "$path" "root$path"
    done < "$efibootmgrClosure/store-paths"

    module_dir="$kernelModules/lib/modules/$modDirVersion/kernel/fs/efivarfs"
    if [ -d "$module_dir" ]; then
      mod=$(find "$module_dir" -name 'efivarfs.ko*' -print -quit)
      if [ -n "$mod" ]; then
        install -Dm644 "$mod" "root/lib/modules/$modDirVersion/$(basename "$mod")"
      fi
    fi

    ln -s ${pkgs.efibootmgr}/bin/efibootmgr root/bin/efibootmgr

    mkdir -p "$out"
    (
      cd root
      find . -print0 | sort -z \
        | cpio --quiet -o -H newc -R +0:+0 --reproducible --null \
        | gzip -9n
    ) > "$out/initrd"
    ln -s initrd "$out/initrd.gz"
  '';

  # Trampoline specialisation for non-systemd-boot bootloaders: boots the
  # host's signed kernel with the minimal initramfs above instead of the full
  # NixOS system, so it only sets BootNext and reboots into the EAC system.
  trampolineConfig = {
    boot.initrd.enable = lib.mkForce true;
    boot.initrd.secrets = lib.mkForce { };
    system.build.initialRamdisk = lib.mkForce trampolineInitrd;
  };
in
{
  options.nix-eac = {
    enable = lib.mkEnableOption ''
      the EAC v2 gaming specialisation for NixOS
    '';

    nvidia-driver = {
      enable = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Install the CachyOS-signed NVIDIA kernel module inside the
          specialisation. When null, the setting follows the host:
          true if "nvidia" is in services.xserver.videoDrivers, false otherwise.
        '';
      };
      open = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Use the open NVIDIA module (Turing / RTX 20 and newer). Set to false
          for Maxwell, Pascal and Volta.
        '';
      };
    };

    service = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Wire up Epic's EAC service inside the specialisation. Epic's own
          installer installs the service files; this only adds the NixOS
          compatibility settings.
        '';
      };
    };

    launcher = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Enable Flatpak and install the Epic Games Launcher inside the
          specialisation, with write access to ~/Games.
        '';
      };
      appId = lib.mkOption {
        type = lib.types.str;
        default = "com.epicgames.launcher";
        description = "Flatpak application ID of the Epic Games Launcher.";
      };
    };

    entryLabel = lib.mkOption {
      type = lib.types.str;
      default = "CachyOS EAC";
      description = "Firmware boot entry label of the signed systemd-boot.";
    };

    esp = {
      disk = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/dev/nvme0n1";
        description = ''
          Disk that holds the ESP. When null, it is read from the mounted ESP.
        '';
      };
      part = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "1";
        description = ''
          Partition number of the ESP on that disk. When null, it is read from
          the mounted ESP.
        '';
      };
    };

    manageLoaderConf = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Only for the chainload mode. Write $esp/loader/loader.conf with a zero
        timeout and the EAC entry as default. systemd-boot reads this file from
        the ESP root, so disable it if another systemd-boot installation shares
        the same ESP. Not used when the system already boots through
        systemd-boot, because then NixOS owns that file.
      '';
    };
  };

  # The specialisation / EAC target configuration is evaluated again with this
  # module, so skip the parent-only boot plumbing inside it (isSpecialisation = true).
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      nixpkgs.config.allowUnfree = lib.mkIf nvidiaEnabled (lib.mkDefault true);
    })

    (lib.mkIf (cfg.enable && !config.isSpecialisation) {
      environment.systemPackages = [
        pkgs.sbctl
        pkgs.sbsigntool
        pkgs.tpm2-tools
        pkgs.efibootmgr
        pkgs.efitools
      ]
      ++ lib.optionals chainload [
        efiEntry
        bootScript
      ];

      # One-time enrollment of the CachyOS CA. Startup runs once per boot and is
      # a no-op after the state file exists.
      systemd.services.nix-eac-enroll-ca = {
        description = "Enroll the CachyOS EAC CA into the Secure Boot db";
        wantedBy = [ "multi-user.target" ];
        unitConfig = {
          ConditionPathIsDirectory = "/sys/firmware/efi";
          ConditionPathExists = "!/var/lib/nix-eac/ca-enrolled";
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${enrollCa}/bin/nix-eac-enroll-ca";
        };
      };

      # The system already boots through systemd-boot: replace the loader with
      # the signed one, as xddxdd/nix-cachyos-kernel does. NixOS keeps its own
      # entry, its config and its firmware entry, and lists the EAC
      # specialisation in the same menu.
      systemd.package = lib.mkIf usesSystemdBoot (lib.mkDefault eacPkgs.systemd-with-signed-bootloader);

      # Any other loader stays in place. The signed systemd-boot, EAC kernel,
      # initrd and loader entry are copied to the ESP and registered as a UEFI
      # boot entry.
      system.activationScripts.nix-eac-bootloader = lib.mkIf chainload {
        text = placeBootloader;
      };

      # Validate the EAC target configuration (whether it is the specialisation
      # in systemd-boot mode or the separately evaluated system in chainload mode).
      assertions = [
        {
          assertion =
            eacTargetConfig.boot.kernelPackages.kernel == eac.kernel
            && eacTargetConfig.boot.kernelPatches == [ ];
          message = "nix-eac requires the unmodified CachyOS EAC kernel.";
        }
        {
          assertion =
            !nvidiaEnabled || eacTargetConfig.hardware.nvidia.package.version == nvidiaModule.version;
          message = "nix-eac requires matching NVIDIA userspace and the official signed CachyOS module.";
        }
        {
          assertion = lib.all (
            pkg:
            lib.elem pkg (
              [
                eac.r8125
                eac.zfs_cachyos
              ]
              ++ lib.optional nvidiaEnabled nvidiaModule
            )
          ) eacTargetConfig.boot.extraModulePackages;
          message = "nix-eac only supports the official CachyOS NVIDIA, Realtek r8125 and ZFS extra modules.";
        }
      ];

      specialisation.eac-gaming = {
        inheritParentConfig = true;
        configuration = if usesSystemdBoot then eacSystemModule else trampolineConfig;
      };
    })
  ];
}
