.PHONY: all clean clean_image

# This Makefile is driven by the justfile; most variables come in via env.
# Targets with a leading "." are sentinel files that track whether a stage has
# completed successfully, so reruns skip already-finished work.

RELEASE ?= trixie
ROOT_PW ?= 0000
USER_LOGIN ?= kalm
USER_PW ?= 0000
# SSH authorized_keys baked into the image (one public key per line). Ported from
# the AOSP track — mainline was missing it, so mainline images shipped password-only
# and flash-ssh.sh (BatchMode key auth) could never authenticate to a mainline unit.
SSH_AUTHORIZED_KEYS ?= rootfs/authorized_keys
HOSTNAME ?= fold
# Pinned because trixie drops kmscon; snagged from the Debian pool arm64 builds.
KMSCON_URL ?= http://ftp.us.debian.org/debian/pool/main/k/kmscon/kmscon_9.0.0-4_arm64.deb
# felix's super partition is 2082816 × 4096B = 8136.9 MiB, split into TWO 4068 MiB
# rootfs halves (A/B) that the initramfs maps one at a time via dm-linear (the
# 90rootfs-slot dracut module). Size the image to fit ONE half — 4000M leaves
# slack inside a 4068 MiB slot. Raising it past 4068 overruns slot A into slot B.
SIZE ?= 4000M
SYSROOT_DIR ?= rootfs/sysroot
KERNEL_SOURCE_DIR ?= kernel/source
KERNEL_BUILD_DIR ?= $(KERNEL_SOURCE_DIR)/out
KERNEL_DEFCONFIG ?= defconfig
KERNEL_CROSS_COMPILE ?= aarch64-linux-gnu-
# Relative path inside $(KERNEL_BUILD_DIR) to the compiled felix device tree.
KERNEL_DTB ?= arch/arm64/boot/dts/exynos/google/gs201-felix.dtb
APT_PACKAGES_FILE ?= rootfs/packages.txt
MODULE_ORDER_PATH ?= rootfs/module_order.txt
ROOTFS_IMG ?= boot/rootfs.img
MKBOOTIMG ?= tools/mkbootimg/mkbootimg.py
OVERLAY_DIR ?= rootfs/overlay
# Overlay files that have been deleted from rootfs/overlay/ but must also be
# removed from the sysroot. The overlay rsync is deliberately not --delete (the
# overlay is a sparse graft onto a full Debian install), and the sysroot is not
# wiped between builds, so a git-rm'd overlay file otherwise keeps shipping -- a
# retired unit stays ENABLED while the build reports success. Paths are
# sysroot-relative; entries can be dropped once the sysroot has been rebuilt.
RETIRED_OVERLAY_PATHS ?= \
	usr/local/sbin/usb-host-recover \
	etc/systemd/system/usb-host-recover.service \
	etc/systemd/system/multi-user.target.wants/usb-host-recover.service
VENDOR_FIRMWARE_STAGE ?= rootfs/vendor-firmware/extracted

# Standard out-of-tree kbuild invocation. O=out keeps build artifacts under
# kernel/source/out/ so the submodule's worktree stays clean.
KMAKE := $(MAKE) -C $(KERNEL_SOURCE_DIR) ARCH=arm64 CROSS_COMPILE=$(KERNEL_CROSS_COMPILE) O=out

OVERLAY_FILES := $(shell find $(OVERLAY_DIR) -type f 2>/dev/null)

# Static aarch64-musl binaries cross-compiled from the tools/pixel-bootctl and
# tools/pixel-ota submodules and copied into the overlay tree (replacing the old
# pixel-devinfo). pixel-bootctl does the ufs-bsg/devinfo A/B slot switch +
# mark-successful; pixel-ota does the in-place rootfs OTA. Static musl => no
# glibc/ld dependency, so the binaries run unchanged on the Debian rootfs.
PIXEL_BOOTCTL_DIR ?= tools/pixel-bootctl
PIXEL_BOOTCTL_TARGET ?= aarch64-unknown-linux-musl
PIXEL_BOOTCTL_BIN ?= $(PIXEL_BOOTCTL_DIR)/target/$(PIXEL_BOOTCTL_TARGET)/release/pixel-bootctl
PIXEL_BOOTCTL_OVERLAY ?= $(OVERLAY_DIR)/usr/local/bin/pixel-bootctl
PIXEL_BOOTCTL_SOURCES := $(wildcard $(PIXEL_BOOTCTL_DIR)/Cargo.toml $(PIXEL_BOOTCTL_DIR)/Cargo.lock $(PIXEL_BOOTCTL_DIR)/src/*.rs)

PIXEL_OTA_DIR ?= tools/pixel-ota
PIXEL_OTA_BIN ?= $(PIXEL_OTA_DIR)/target/$(PIXEL_BOOTCTL_TARGET)/release/pixel-ota
PIXEL_OTA_OVERLAY ?= $(OVERLAY_DIR)/usr/local/bin/pixel-ota
PIXEL_OTA_SOURCES := $(wildcard $(PIXEL_OTA_DIR)/Cargo.toml $(PIXEL_OTA_DIR)/Cargo.lock $(PIXEL_OTA_DIR)/src/*.rs)

# Open-GPU userland: the junkyard-computing/mesa `felix-g710` fork (Panfrost
# gallium + rusticl OpenCL + PanVK Vulkan, with the Mali-G710 model entry).
# `.build_mesa` clones the fork host-side and builds it in the nspawn sysroot
# (tools/build-mesa/build-in-sysroot.sh), caching the .so's + ICDs to
# $(MESA_OUT). `.install_mesa` bakes them into /opt/mesa-g710 in the image.
# The build is expensive (~1hr first time under qemu) but the cache dir and its
# sentinel are PRESERVED across `clean_rootfs` (ninja resumes), like the kernel.
MESA_FORK_URL ?= https://github.com/junkyard-computing/mesa.git
MESA_FORK_BRANCH ?= rebase/mesa-26.3.2
# Pinned exact revision on $(MESA_FORK_BRANCH) for reproducible builds. Bump this
# deliberately when advancing the fork; without it the build tracks the branch
# tip and a silent upstream commit changes what ships. Changing it re-runs
# .build_mesa (via the .mesa-rev stamp).
# 5c608fe4 = 9ffa5e30 + "pan/bi: align SSA spill slots on the absolute TLS
# offset", the upstream fix for llama.cpp q3_K/q6_K mat-vec at n=5/7 returning
# wrong results / faulting (a vec4 spill slot crossed a 16-byte boundary in
# packed TLS whenever the shader's scratch size was 8 mod 16). Intended to
# retire BIFROST_MESA_DEBUG=nossara and GGML_VK_Q6K_N5_WORKAROUND once the raw
# MUL_MAT suite passes on hardware.
# 9ffa5e30 = rebase/mesa-26.3.2: the exp/wls-offsets stack below (48 commits,
# context-only changes) rebased onto the mesa-26.3.2 tag. Built + booted on the
# mainline rig 2026-12-18 with kernel 7.4-rc6. Previously:
# 6f95d7de = exp/wls-offsets: bd0debe9 (the PanVK build validated on the
# mainline rig 2026-10-01: llama.cpp prefill/decode, FA suite, Qwen3-30B decode)
# plus ALU rematerialization on by default when register demand is far over
# budget (ggml q2_K MUL_MAT_ID 2.8 -> 8.7 GFLOPS on G710, other types within
# noise, same correctness) and an off-by-default PAN_REMAT_XBLOCK knob.
# bd0debe9 replaced felix-g710 3ca7ae7 (July), whose PanVK miscompiles
# llama.cpp's integer-dot matmuls into an INSTR_BARRIER_FAULT device loss. LOCAL
# DEBUG commits are env-gated and inert by default. Override on the CLI to build
# a different rev.
MESA_FORK_REV ?= 5c608fe42612f44f6cf48733da2501c626eeaf29
MESA_DIR ?= build/mesa
MESA_SRC ?= $(MESA_DIR)/src
MESA_OUT ?= $(MESA_DIR)/out
MESA_PREFIX ?= /opt/mesa-g710
MESA_BUILD_SCRIPT ?= tools/build-mesa/build-in-sysroot.sh

# --resolv-conf=bind-host overrides the container's /etc/resolv.conf for the
# lifetime of the nspawn session. Packages.txt installs systemd-resolved,
# whose postinst points /etc/resolv.conf at a stub that only resolves when
# systemd-resolved is running (it isn't, under nspawn). Without this flag,
# any nspawn call after that postinst loses DNS, including reruns.
# --register=no + --keep-unit let nspawn run inside containers that don't have
# systemd-machined / a unit manager (e.g. tools/dockershell), and are harmless
# on a host with full systemd. dbus must be reachable; tools/dockershell starts
# a system dbus on container entry.
# Wrap nspawn through tools/nspawn-wrap.sh: cleans stale sysroot/dev, fixes the
# debootstrap /proc absolute-symlink ELOOP, binds /nix/store for the binfmt qemu,
# and calls nspawn directly under /.dockerenv. Required for the dockershell build.
NSPAWN_WRAP := sudo tools/nspawn-wrap.sh $(SYSROOT_DIR) --
NSPAWN := $(NSPAWN_WRAP) --resolv-conf=bind-host

# Running `make` directly bypasses the env vars set by the justfile (notably
# KERNEL_VERSION, which is read from kernel/kernel_version). Always go through
# `just all` so those are in scope.
all:
	@echo "Use 'just all' instead so KERNEL_VERSION and friends are exported."
	@just --list

.create_image:
	mkdir -p $(SYSROOT_DIR)
	sudo fallocate -l $(SIZE) $(ROOTFS_IMG)
	sudo mkfs.ext4 -F -L rootfs $(ROOTFS_IMG)
	touch $@

.debootstrap: .create_image
	just mount_rootfs
	# --components: debootstrap defaults to `main` only and bakes that into the
	# sysroot's sources.list. firmware-realtek (the r8152 dongle's errata patch —
	# mandatory, see the network section of CLAUDE.md) ships in non-free-firmware,
	# so enable it here or apt later reports "no installation candidate".
	sudo debootstrap --variant=minbase --components=main,non-free-firmware --include=symlinks --arch=arm64 --foreign $(RELEASE) $(SYSROOT_DIR)
	$(NSPAWN_WRAP) -D $(SYSROOT_DIR) debootstrap/debootstrap --second-stage
	$(NSPAWN_WRAP) -D $(SYSROOT_DIR) symlinks -cr .
	$(NSPAWN_WRAP) -D $(SYSROOT_DIR) sh -c "echo root:$(ROOT_PW) | chpasswd"
	$(NSPAWN_WRAP) -D $(SYSROOT_DIR) sh -c "echo $(HOSTNAME) > /etc/hostname"
	just unmount_rootfs
	touch $@

# Revision stamps. A gitlink bump of kernel/source or a new MESA_FORK_REV changes
# no file the build stages otherwise depend on, so the sentinels stayed satisfied
# and the OLD kernel / Mesa shipped. Each stamp is rewritten only when its
# revision actually changes, so an unchanged tree stays a no-op.
KERNEL_REV := $(shell git -C $(KERNEL_SOURCE_DIR) rev-parse HEAD 2>/dev/null)
.kernel-rev: FORCE
	@echo '$(KERNEL_REV)' | cmp -s - $@ || echo '$(KERNEL_REV)' > $@
.mesa-rev: FORCE
	@echo '$(MESA_FORK_REV)' | cmp -s - $@ || echo '$(MESA_FORK_REV)' > $@
.PHONY: FORCE
FORCE:

.build_kernel: kernel/custom_defconfig_mod/felix.config .kernel-rev
	$(KMAKE) $(KERNEL_DEFCONFIG)
	# Merge the felix fragment on top of the mainline defconfig: forces
	# VA_BITS=48 / no-LPA2 and turns off ARMv8.5+ extensions the GS201 cores
	# don't implement. Without this the kernel hangs silently in head.S MMU
	# setup (before earlycon is up) and the platform watchdog reboots.
	KCONFIG_CONFIG=$(KERNEL_BUILD_DIR)/.config \
		$(KERNEL_SOURCE_DIR)/scripts/kconfig/merge_config.sh -m -O $(KERNEL_BUILD_DIR) \
		$(KERNEL_BUILD_DIR)/.config $(CURDIR)/kernel/custom_defconfig_mod/felix.config
	$(KMAKE) olddefconfig
	# Assert the fragment actually took. merge_config warns about overridden
	# symbols, but olddefconfig will silently DROP any option whose
	# dependencies the toolchain can't satisfy, and the build then succeeds
	# without the feature. That is how a dockershell build shipped a kernel
	# with no Edge TPU: the image had cargo (for the musl cross-builds) but not
	# the kernel-Rust prerequisites, so RUST_IS_AVAILABLE failed,
	# CONFIG_RUSTC_VERSION came out 0, CONFIG_RUST=y was discarded, and
	# CONFIG_DRM_ACCEL_EDGETPU=m went with it. It booted fine and looked fine.
	# A requested =m may legitimately come back =y (something selected it);
	# anything weaker than requested is a silent feature loss, so fail.
	@echo "Verifying the felix config fragment survived olddefconfig"
	@miss=0; \
	while IFS= read -r line; do \
		case "$$line" in CONFIG_*=y|CONFIG_*=m) ;; *) continue ;; esac; \
		sym=$${line%%=*}; want=$${line##*=}; \
		got=$$(grep -m1 "^$$sym=" $(KERNEL_BUILD_DIR)/.config 2>/dev/null | cut -d= -f2); \
		[ -z "$$got" ] && got="(unset)"; \
		if [ "$$want" = y ] && [ "$$got" != y ]; then \
			echo "  $$sym: requested =y, got $$got"; miss=$$((miss+1)); \
		elif [ "$$want" = m ] && [ "$$got" != m ] && [ "$$got" != y ]; then \
			echo "  $$sym: requested =m, got $$got"; miss=$$((miss+1)); \
		fi; \
	done < $(CURDIR)/kernel/custom_defconfig_mod/felix.config; \
	if [ "$$miss" -ne 0 ]; then \
		echo "ERROR: $$miss option(s) from felix.config did not survive olddefconfig."; \
		echo "       The build would silently omit those features. Check the toolchain"; \
		echo "       (e.g. CONFIG_RUSTC_VERSION=0 means kernel Rust is unavailable)."; \
		exit 1; \
	fi
	# DTC_FLAGS=-@ makes dtc emit the __symbols__ node into the compiled dtbs.
	# Without it, the felix bootloader refuses to boot because its factory
	# dtbo partition's phandle fixups can't resolve against a symbol-less dtb
	# (ufdt_overlay_do_fixups: "No node __symbols__ in main dtb").
	$(KMAKE) -j$(shell nproc) DTC_FLAGS=-@ Image modules dtbs
	lz4 -f -9 $(KERNEL_BUILD_DIR)/arch/arm64/boot/Image $(KERNEL_BUILD_DIR)/arch/arm64/boot/Image.lz4
	@echo "Updating kernel version string"
	cat $(KERNEL_BUILD_DIR)/include/config/kernel.release > kernel/kernel_version
	# A kernel built from a git checkout must carry -g<sha> in its version.
	# When setlocalversion cannot reach git -- e.g. this is a git *worktree* and
	# the owning gitdir isn't visible, as happened inside the build container --
	# it silently degrades to a bare "7.2.0-rcN". The build still succeeds, which
	# is the hazard: every such build then installs modules to the SAME
	# /lib/modules/<ver> and boots to an unidentifiable `uname -r`, so a module
	# vermagic mismatch on-device becomes very hard to diagnose (and a stale .ko
	# from a previous build can silently survive an install). Fail loudly here
	# rather than ship an unidentifiable kernel.
	@if git -C $(KERNEL_SOURCE_DIR) rev-parse --git-dir >/dev/null 2>&1; then \
		v=$$(cat kernel/kernel_version); \
		case "$$v" in \
		*-g[0-9a-f]*) ;; \
		*) echo "ERROR: kernel version '$$v' carries no -g<sha>, but $(KERNEL_SOURCE_DIR)"; \
		   echo "       is a git checkout -- setlocalversion could not reach git."; \
		   echo "       Refusing to build unidentifiable modules; check the gitdir is visible."; \
		   exit 1;; \
		esac; \
	fi
	touch $@

.sync_vendor_firmware:
	just sync_vendor_firmware
	touch $@

.install_vendor_firmware: .debootstrap .sync_vendor_firmware
	just mount_rootfs
	sudo mkdir -p $(SYSROOT_DIR)/vendor/firmware
	sudo rsync -a $(VENDOR_FIRMWARE_STAGE)/firmware/ $(SYSROOT_DIR)/vendor/firmware/
	# Panthor (Mali-G710 CSF) requests 'arm/mali/arch10.8/mali_csffw.bin'
	# relative to firmware_class.path=/vendor/firmware. The felix OTA ships
	# the file as /vendor/firmware/mali_csffw-r54p2.bin (and a few older
	# versions). Symlink the newest into the path panthor expects.
	sudo mkdir -p $(SYSROOT_DIR)/vendor/firmware/arm/mali/arch10.8
	sudo ln -sf ../../../mali_csffw-r54p2.bin \
		$(SYSROOT_DIR)/vendor/firmware/arm/mali/arch10.8/mali_csffw.bin
	just unmount_rootfs
	touch $@

# Static aarch64-musl cross-build via the Rust toolchain's bundled rust-lld
# (-C strip), so no external aarch64 gcc/strip is needed; works in the flake
# devShell or any host with the aarch64-unknown-linux-musl rustup target.
.build_pixel_bootctl: $(PIXEL_BOOTCTL_SOURCES)
	cd $(PIXEL_BOOTCTL_DIR) && \
		RUSTFLAGS="-C linker=rust-lld -C strip=symbols" \
		cargo build --release --target $(PIXEL_BOOTCTL_TARGET)
	mkdir -p $(dir $(PIXEL_BOOTCTL_OVERLAY))
	install -m 0755 $(PIXEL_BOOTCTL_BIN) $(PIXEL_BOOTCTL_OVERLAY)
	touch $@

# pixel-ota: identical cross-build recipe to pixel-bootctl.
.build_pixel_ota: $(PIXEL_OTA_SOURCES)
	cd $(PIXEL_OTA_DIR) && \
		RUSTFLAGS="-C linker=rust-lld -C strip=symbols" \
		cargo build --release --target $(PIXEL_BOOTCTL_TARGET)
	mkdir -p $(dir $(PIXEL_OTA_OVERLAY))
	install -m 0755 $(PIXEL_OTA_BIN) $(PIXEL_OTA_OVERLAY)
	touch $@

# Build the open-GPU Mesa userland (rusticl OpenCL + PanVK Vulkan + Panfrost)
# in the nspawn sysroot and cache the result to $(MESA_OUT). Depends on
# .install_packages so apt + the base image are ready; the fork is cloned
# host-side (fast) and bind-mounted at /mesa. Expensive first run (~1hr under
# qemu); ninja resumes from the persisted $(MESA_DIR)/build tree on reruns, so
# even after a `clean_rootfs` (which preserves this sentinel) the re-run only
# reinstalls build deps + relinks, not a full rebuild.
.build_mesa: .install_packages $(MESA_BUILD_SCRIPT) .mesa-rev
	mkdir -p $(MESA_SRC) $(MESA_DIR)/build $(MESA_OUT)
	# Clone or update the fork host-side (native git, not under qemu). Fetch the
	# PINNED rev (MESA_FORK_REV), not the branch tip, for reproducibility.
	# The image must ship exactly MESA_FORK_REV. Local edits in this tree used to
	# either block the checkout or, when they did not collide, ride silently into
	# the image (a July debug hack printing "PAN2T" on every shader compile
	# shipped that way). Stash them, named, so nothing is lost and the build is
	# clean.
	if [ -d $(MESA_SRC)/.git ] && [ -n "$$(git -C $(MESA_SRC) status --porcelain --untracked-files=no)" ]; then \
		echo "WARNING: $(MESA_SRC) has local changes; stashing them before checking out $(MESA_FORK_REV)"; \
		git -C $(MESA_SRC) stash push -m "auto-stash by .build_mesa $$(date -Is) before $(MESA_FORK_REV)"; \
	fi
	if [ -d $(MESA_SRC)/.git ]; then \
		git -C $(MESA_SRC) fetch --depth 1 origin $(MESA_FORK_REV) && \
		git -C $(MESA_SRC) checkout -B $(MESA_FORK_BRANCH) FETCH_HEAD; \
	else \
		rm -rf $(MESA_SRC) && \
		git clone $(MESA_FORK_URL) $(MESA_SRC) && \
		git -C $(MESA_SRC) fetch --depth 1 origin $(MESA_FORK_REV) && \
		git -C $(MESA_SRC) checkout -B $(MESA_FORK_BRANCH) FETCH_HEAD; \
	fi
	# build-mesa.sh resumes ninja whenever build.ninja exists. That is right for a
	# rerun of the same rev, but a different source tree must start clean rather
	# than reconfigure on top of the old one's objects. (The tree is written as
	# root inside nspawn, hence sudo.)
	if [ "$$(cat $(MESA_DIR)/build/.src-rev 2>/dev/null)" != "$(MESA_FORK_REV)" ]; then \
		sudo find $(MESA_DIR)/build -mindepth 1 -delete; \
	fi
	just mount_rootfs
	# Bind the host mesa work dir into the sysroot at /mesa and run the build.
	$(NSPAWN) --bind="$(CURDIR)/$(MESA_DIR):/mesa" \
		--bind-ro="$(CURDIR)/$(MESA_BUILD_SCRIPT):/build-mesa.sh" \
		-D $(SYSROOT_DIR) bash /build-mesa.sh
	just unmount_rootfs
	test -f $(MESA_OUT)/libRusticlOpenCL.so.1 || \
		{ echo "ERROR: mesa build produced no libRusticlOpenCL.so.1"; exit 1; }
	echo '$(MESA_FORK_REV)' | sudo tee $(MESA_DIR)/build/.src-rev >/dev/null
	touch $@

# Bake the cached Mesa libs into the image at $(MESA_PREFIX), register the
# rusticl + PanVK ICDs system-wide, and wire the loader + RUSTICL_ENABLE so the
# open GPU works out of the box (no LD_LIBRARY_PATH / env needed on-device).
.install_mesa: .build_mesa .install_packages
	just mount_rootfs
	sudo mkdir -p $(SYSROOT_DIR)$(MESA_PREFIX)/lib
	# --delete: $(MESA_PREFIX)/lib is ours alone, and without it a Mesa bump left
	# the previous build's versioned files behind (26.2's libgallium kept riding
	# along next to 26.3's, since the sysroot is never wiped).
	sudo rsync -a --delete $(MESA_OUT)/ $(SYSROOT_DIR)$(MESA_PREFIX)/lib/
	# ICD manifests in the standard search dirs so clinfo/vulkaninfo find them.
	sudo mkdir -p $(SYSROOT_DIR)/etc/OpenCL/vendors $(SYSROOT_DIR)/usr/share/vulkan/icd.d
	sudo cp $(MESA_OUT)/rusticl-g710.icd $(SYSROOT_DIR)/etc/OpenCL/vendors/rusticl-g710.icd
	sudo cp $(MESA_OUT)/panvk-g710.json $(SYSROOT_DIR)/usr/share/vulkan/icd.d/panvk-g710.json
	# Loader path + rusticl driver selection, system-wide.
	echo "$(MESA_PREFIX)/lib" | sudo tee $(SYSROOT_DIR)/etc/ld.so.conf.d/mesa-g710.conf >/dev/null
	# Rewrite rather than append: this stage re-runs on every Mesa bump, and a
	# plain `tee -a` piled up one copy of each line per run. Also drops
	# PAN_PRESSURE_UNROLL (felix-g710's opt-in loop-unroll pass), which no longer
	# exists at the pinned rev.
	sudo touch $(SYSROOT_DIR)/etc/environment
	sudo sed -i -e "/^RUSTICL_ENABLE=/d" -e "/^PAN_PRESSURE_UNROLL=/d" $(SYSROOT_DIR)/etc/environment
	echo "RUSTICL_ENABLE=panfrost" | sudo tee -a $(SYSROOT_DIR)/etc/environment >/dev/null
	$(NSPAWN) -D $(SYSROOT_DIR) ldconfig
	just unmount_rootfs
	touch $@

.install_packages: .debootstrap .build_pixel_bootctl .build_pixel_ota $(APT_PACKAGES_FILE) $(OVERLAY_FILES) $(wildcard $(SSH_AUTHORIZED_KEYS))
	just mount_rootfs
	# Belt-and-suspenders for firmware-realtek: .debootstrap now enables
	# non-free-firmware for fresh builds, but a sysroot debootstrapped before that
	# fix (or kept across a rebuild) still carries a main-only sources.list, which
	# makes firmware-realtek "no installation candidate". Add the component first.
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"grep -q non-free-firmware /etc/apt/sources.list \
		|| sed -i '/^deb .* main/ s/$$/ non-free-firmware/' /etc/apt/sources.list"
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c "apt-get update"
	# Locale setup.
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"DEBIAN_FRONTEND=noninteractive apt-get -y install locales apt-utils"
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"export DEBIAN_FRONTEND=noninteractive; \
		sed -i -e 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen \
		&& dpkg-reconfigure locales \
		&& update-locale en_US.UTF-8"
	# Pre-stage the pinned kmscon .deb (trixie dropped the package) so the
	# single apt-get install below resolves its deps alongside packages.txt.
	sudo curl -L --fail -o $(SYSROOT_DIR)/var/cache/apt/archives/kmscon.deb "$(KMSCON_URL)"
	# Packages from rootfs/packages.txt plus the staged kmscon .deb.
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"DEBIAN_FRONTEND=noninteractive apt-get -y install $(APT_PACKAGES) /var/cache/apt/archives/kmscon.deb"
	# Unprivileged user with passwordless sudo. Paired with the autologin
	# override in rootfs/overlay/etc/systemd/system/kmsconvt@.service.d/.
	# render,video: access /dev/dri/renderD129 (panthor) + card nodes for the
	# open-GPU stack (rusticl/PanVK) without sudo. The usermod runs
	# unconditionally so the groups are correct even on an incremental rebuild
	# where the user already exists (useradd -G only applies at create time).
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"id -u $(USER_LOGIN) >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo,render,video $(USER_LOGIN)"
	$(NSPAWN) -D $(SYSROOT_DIR) usermod -aG sudo,render,video $(USER_LOGIN)
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"echo $(USER_LOGIN):$(USER_PW) | chpasswd"
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"echo '%sudo ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/99-sudo-nopasswd \
		&& chmod 0440 /etc/sudoers.d/99-sudo-nopasswd"
	# SSH authorized_keys — baked here (not via the overlay) because git can't track
	# the 0600 mode / non-root ownership, same reason as the sudoers drop-in above.
	@if [ -s "$(SSH_AUTHORIZED_KEYS)" ]; then \
		echo "  installing SSH keys from $(SSH_AUTHORIZED_KEYS)"; \
		sudo mkdir -p "$(SYSROOT_DIR)/home/$(USER_LOGIN)/.ssh"; \
		sudo cp "$(SSH_AUTHORIZED_KEYS)" "$(SYSROOT_DIR)/home/$(USER_LOGIN)/.ssh/authorized_keys"; \
		$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
			"chown -R $(USER_LOGIN):$(USER_LOGIN) /home/$(USER_LOGIN)/.ssh \
			&& chmod 0700 /home/$(USER_LOGIN)/.ssh \
			&& chmod 0600 /home/$(USER_LOGIN)/.ssh/authorized_keys"; \
		echo "  installed $$(grep -cvE '^[[:space:]]*(#|$$)' "$(SSH_AUTHORIZED_KEYS)") key(s) for $(USER_LOGIN)"; \
	else \
		echo "  WARNING: no $(SSH_AUTHORIZED_KEYS) — image is PASSWORD-ONLY; flash-ssh key auth will fail."; \
	fi
	# systemd-backlight@.service pulls felix into systemd "degraded" on every
	# boot; mask it (symlink to /dev/null) to keep `systemctl is-system-running`
	# green.
	$(NSPAWN) -D $(SYSROOT_DIR) \
		ln -sf /dev/null /etc/systemd/system/systemd-backlight@.service
	# Prefer NetworkManager over dhcpcd and pre-seed a DHCP ethernet profile.
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl disable dhcpcd
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl enable NetworkManager
	$(NSPAWN) -D $(SYSROOT_DIR) sh -c \
		"nmcli --offline connection add type ethernet con-name default_connection ipv4.method auto autoconnect true \
		> /etc/NetworkManager/system-connections/default_connection.nmconnection"
	$(NSPAWN) -D $(SYSROOT_DIR) chmod 600 /etc/NetworkManager/system-connections/default_connection.nmconnection
	# usb0 (CDC-NCM gadget) is deliberately NOT managed by NetworkManager.
	# Ported from the AOSP track: usr/local/sbin/usb_gadget brings usb0 up, sets
	# 10.42.0.1/24, and runs dnsmasq on it itself; etc/NetworkManager/conf.d/
	# 10-unmanage-usb0.conf marks usb0 unmanaged so the wildcard default_connection
	# can't claim it, run DHCP on a server-less point-to-point cable, time out, and
	# flush the address out from under the script. Remove any usb0-gadget NM
	# profile a prior build of this image left in the (persistent) sysroot.
	$(NSPAWN) -D $(SYSROOT_DIR) rm -f /etc/NetworkManager/system-connections/usb0-gadget.nmconnection
	# Apply tracked overlay (usb_gadget, blacklist.conf, custom service, ...).
	sudo rsync -a $(OVERLAY_DIR)/ $(SYSROOT_DIR)/
	# ...and remove the ones retired from it (see RETIRED_OVERLAY_PATHS).
	sudo rm -f $(addprefix $(SYSROOT_DIR)/,$(RETIRED_OVERLAY_PATHS))
	# usb-gadget: the overlay has shipped the script + unit for a while, but
	# nothing ever enabled the unit, so the gadget was dead code in every
	# image. Enable it. This is safe for the dongle path and does NOT pin the
	# port to device-role: the unit is gated on
	# ConditionPathExistsGlob=/sys/class/udc/*, and a UDC only exists when the
	# Type-C port lands device-role (cabled to a PC). With the dongle attached
	# the port is data=host, there is no UDC, and the unit no-ops -- so
	# ethernet+charging and gadget+fastboot coexist, selected by what is
	# plugged in. 99-usb-gadget.rules additionally starts it on UDC hot-plug,
	# since the cable is moved at runtime rather than only at boot.
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl enable usb-gadget.service
	# pstore-beacon: surface previous-boot panic dmesg/console/pmsg from
	# /sys/fs/pstore to /dev/kmsg (UART) and archive to /var/log/pstore.
	# systemd-pstore.service would otherwise race us for the records, so mask
	# it — our beacon is the single owner of /sys/fs/pstore consumption.
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl enable pstore-beacon.service
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl mask systemd-pstore.service
	# serial-getty@ttyGS0: give the gadget's ACM port a login console, but start
	# it from udev (99-gadget-getty.rules, on /dev/ttyGS0 appearance) instead of
	# ENABLING the instance. An enabled serial-getty@ttyGS0 blocks boot ~90s
	# waiting on dev-ttyGS0.device (BindsTo/After=dev-%i.device) whenever the
	# gadget isn't up. So unmask (a masked unit can't be started by the udev
	# SYSTEMD_WANTS) and disable (drop any prior .wants link) — the udev rule
	# owns starting it exactly when /dev/ttyGS0 appears.
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl unmask serial-getty@ttyGS0.service || true
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl disable serial-getty@ttyGS0.service || true
	# dnsmasq is installed ONLY to serve DHCP on the usb0 gadget link, launched
	# ad-hoc in its own transient unit by usr/local/sbin/usb_gadget bound to usb0.
	# Debian enables dnsmasq.service on install; that system-wide instance binds
	# the wildcard and would answer DHCP on the WIRED net too (a rogue DHCP server
	# on the lab LAN). Disable it — the gadget script's --bind-interfaces instance
	# is the only one that should ever run.
	$(NSPAWN) -D $(SYSROOT_DIR) systemctl disable dnsmasq.service || true
	just unmount_rootfs
	touch $@

.install_kernel: .build_kernel .install_packages
	just mount_rootfs
	# Stage modules_install output into rootfs/unpack/ so kbuild runs unprivileged,
	# then sudo-rsync into the mounted sysroot to match the ownership pattern used
	# elsewhere in this pipeline. rootfs/unpack/ is typically root-owned from
	# earlier stages, so we prep the staging subdir with sudo+chown before
	# invoking kbuild unprivileged.
	sudo rm -rf rootfs/unpack/modules_install
	sudo mkdir -p rootfs/unpack/modules_install
	sudo chown $$(id -u):$$(id -g) rootfs/unpack/modules_install
	# Stripped: 95 MB per tree instead of 381 MB (the debug info is never used on-device).
	$(KMAKE) INSTALL_MOD_PATH=$(CURDIR)/rootfs/unpack/modules_install INSTALL_MOD_STRIP=1 modules_install
	# The sysroot is never wiped between builds and untarring/rsyncing never deletes, so every
	# previous kernel's tree stayed in the image: four 381 MB trees filled a device rootfs to 100 %
	# (which silently stopped the persistent journal). A rootfs half only ever boots with its own
	# slot's kernel, so keep exactly the tree being installed and replace it wholesale.
	for d in $(SYSROOT_DIR)/lib/modules/*/; do \
		[ -d "$$d" ] || continue; \
		echo "Removing kernel module tree $$d"; sudo rm -rf "$$d"; \
	done
	sudo rsync -a rootfs/unpack/modules_install/lib/modules/ $(SYSROOT_DIR)/lib/modules/
	sudo cp $(KERNEL_BUILD_DIR)/System.map $(SYSROOT_DIR)/boot/System.map-$(KERNEL_VERSION)
	@echo "Updating module dependencies"
	$(NSPAWN) -D $(SYSROOT_DIR) depmod \
		--errsyms \
		--all \
		--filesyms /boot/System.map-$(KERNEL_VERSION) \
		$(KERNEL_VERSION)
	@echo "Writing dracut force-drivers list"
	# Walk every installed *.ko(.xz|.zst) and ask modinfo for its canonical module
	# name; that avoids having to strip compression suffixes ourselves. Blacklist
	# filter mirrors /etc/modprobe.d/blacklist.conf so dracut doesn't pull those
	# modules into the initramfs (where the modprobe.d blacklist doesn't yet apply).
	sudo sh -c 'find $(SYSROOT_DIR)/lib/modules/$(KERNEL_VERSION)/kernel -type f -name "*.ko*" -exec modinfo -F name {} + > $(MODULE_ORDER_PATH)'
	sudo sed -i '/^bcmdhd4389$$/d; /^exynos_mfc$$/d' $(MODULE_ORDER_PATH)
	just unmount_rootfs
	touch $@

.install_initramfs: .install_kernel .install_packages
	just mount_rootfs
	# Mainline gs201: the storage stack needed to mount /super is all built into
	# the kernel (CONFIG_SCSI_UFSHCD/UFS_EXYNOS, PHY_SAMSUNG_UFS, PINCTRL_EXYNOS,
	# EXT4_FS all =y), so the initramfs needs NO vendor modules to reach root.
	# AOC is dormant on the mainline port (no firmware_class retry-loop that
	# starves UART), so aoc.bin is omitted as well.
	#
	# The previous recipe force-loaded every installed module (~1650) plus each
	# one's firmware and bundled the 21M aoc.bin. That ballooned the vendor
	# ramdisk to ~62M, which overflows the bootloader's ramdisk copy buffer:
	#   [AND] vendor ramdisk copy size: 0x3b8e438 (62448696)
	#   [E] [AND] Ramdisk copy error no memory left
	#   [E] [PXL] failed to boot android -5
	# (the pixel A/B loader then decrements the slot retry and rolls back).
	# A stock-content dracut leaves only what's needed to pivot to the built-in
	# UFS root, keeping the ramdisk small enough to load. Per-subsystem modules
	# load normally from /lib/modules once the real rootfs is up.
	# r8152 (the USB-Ethernet dongle driver) is built-in (CONFIG_USB_RTL8152=y),
	# so it probes the instant the dongle enumerates on the initramfs's built-in
	# xHCI host controller (~1.4s, before switch-root). Its errata-patch firmware
	# (rtl_nic/rtl8153*.fw, from firmware-realtek) lives on the real rootfs, NOT in
	# this initramfs, so that first probe fails `Direct firmware load ... error -2`
	# and the chip binds PATCHLESS and never re-probes — which shows up as the
	# dongle coming up but flaking / failing to hold a DHCP lease ("connected, no
	# IP"). The AOSP track dodges this only because it builds r8152 as a module
	# that loads after switch-root. We install the (tiny, ~1K each) rtl8153/8156
	# USB-GbE patches into the initramfs so that first probe finds them and applies
	# the patch — unlike the 21M aoc.bin, these do not meaningfully grow the ramdisk.
	$(NSPAWN) -D $(SYSROOT_DIR) dracut \
		--kver $(KERNEL_VERSION) \
		--lz4 \
		--show-modules \
		--force \
		--add "rescue bash rootfs-flash rootfs-slot" \
		--install "/lib/firmware/rtl_nic/rtl8153a-2.fw /lib/firmware/rtl_nic/rtl8153a-3.fw /lib/firmware/rtl_nic/rtl8153a-4.fw /lib/firmware/rtl_nic/rtl8153b-2.fw /lib/firmware/rtl_nic/rtl8153c-1.fw /lib/firmware/rtl_nic/rtl8156a-2.fw /lib/firmware/rtl_nic/rtl8156b-2.fw" \
		--kernel-cmdline "rd.shell=0 rd.emergency=reboot"
	just unmount_rootfs
	touch $@

.build_boot: .install_initramfs .install_vendor_firmware .install_mesa
	# Kernel cmdline.
	#   earlycon=exynos4210,mmio32,0x10A00000  UART0 output using the bootloader's
	#                                          divider setup (polled, no reprogramming)
	#   keep_bootcon                           keep earlycon attached even after a
	#                                          full console registers — important
	#                                          if samsung_tty registers and then
	#                                          panics, otherwise printk goes silent
	#                                          and the only signal is the APC
	#                                          early-watchdog reboot 60s later
	#   root=...                               rootfs location (super partition)
	#   rw                                     mount rootfs read-write at the
	#                                          initial mount. Without it the
	#                                          kernel mounts root RO by default
	#                                          and systemd-remount-fs.service
	#                                          only escalates to RW if /etc/fstab
	#                                          says so — debootstrap leaves
	#                                          /etc/fstab empty, so RO sticks.
	#                                          Symptoms when missing: mkdir
	#                                          under /var fails with EROFS,
	#                                          beacons silently lose their logs,
	#                                          journald/sshd writes fail.
	#   firmware_class.path=/vendor/firmware   replaces the stock felix dtb's
	#                                          /chosen/bootargs entry; without it
	#                                          AOC retry-loops and starves UART RX.
	#   rd.udev.children-max=1                 REMOVED 2026-07-19 -- it was the
	#                                          cause of the long-standing "random
	#                                          boot hang". Originally a workaround
	#                                          for the (h6) PWM SBFES wedge
	#                                          (parallel scsi_id INQUIRYs breaking
	#                                          the controller's bus state), to be
	#                                          dropped "once HS-Rate-B works".
	#                                          Measured on felix (UART capture):
	#                                          our module tree emits ~9,700 udev
	#                                          coldplug events per boot. A full
	#                                          coldplug takes 22.9s parallel but
	#                                          >175s serialized to one worker --
	#                                          past dracut-initqueue's 120s
	#                                          `udevadm settle` timeout. Every boot
	#                                          that lost the race stalled ~120s
	#                                          ("Timed out while waiting for udev
	#                                          queue to empty"), and the near-miss
	#                                          against that boundary is exactly why
	#                                          it looked intermittent and
	#                                          config-independent. Removing it:
	#                                          initrd 2m14s -> ~4.6s, total startup
	#                                          ~10s, 0 settle timeouts, 0 UFS errors
	#                                          across repeated reboots (UFS runs HS
	#                                          gear 4, so the original wedge premise
	#                                          no longer holds). Do NOT re-add
	#                                          without re-measuring both numbers.
	#
	# No console=ttySAC0,115200 — samsung_tty stays disabled in gs201-felix.dts
	# until we have a working serial-getty story (tentative attempt with a 200 MHz
	# fixed-clock stub for clk_uart_baud0 produced an APC-early-watchdog bootloop;
	# bisect pending).
	#
	#   reboot=warm                            REQUIRED for `reboot bootloader` to
	#                                          reach fastboot. reboot-mode (see the
	#                                          pmu_alive node in gs201.dtsi) writes
	#                                          the reason 0xfc to PMU SYSIP_DAT0, but
	#                                          the PMU_ALIVE block is cleared by a
	#                                          COLD reset (PSCI SYSTEM_RESET) — the
	#                                          bootloader then reads "Normal Boot".
	#                                          reboot=warm makes psci_sys_reset use
	#                                          SYSTEM_RESET2 (warm), which preserves
	#                                          SYSIP_DAT0 so the bootloader sees 0xfc
	#                                          and enters fastboot. The gs101
	#                                          google,gs101-reboot PMU-SWRESET path
	#                                          can't be used on gs201: BL31 rejects
	#                                          an SMC write to SYSTEM_CONFIGURATION
	#                                          (0x3a00) with -EINVAL. Verified on
	#                                          .138: warm reset → "[PXL] fastboot
	#                                          enter reason: reboot bootloader".
	# log_buf_len=8M + the USB dyndbg are the controller-death evidence (docs/felix-usb-host-controller-death.md):
	#                                          PORTSC per port-change event and the hub's recovery
	#                                          decisions, so a fielded unit records how its link died.
	#                                          Cost on a healthy link: ~300 lines per boot, all at
	#                                          KERN_DEBUG (below loglevel=4, never on the console);
	#                                          8M is <0.1% of RAM and keeps early boot from rotating out.
	# watchdog.stop_on_reboot=0: softdog calls watchdog_stop_on_reboot(), so it disarmed itself
	#                                          the moment reboot() began and systemd's RebootWatchdogSec never
	#                                          covered device_shutdown(); the s3c2410 HW watchdog is disabled by
	#                                          its own .shutdown too. A hang there was permanent (7 h on
	#                                          2026-09-26; reproduced with a blocking .shutdown test module).
	# oops=panic: reboot on any oops rather than run on with a damaged kernel -- an oops taints
	#                                          TAINT_DIE, which also disables the hung-task panic. The main
	#                                          track already sets CONFIG_PANIC_ON_OOPS=y. The oops lands in pstore.
	# cma=128M: the display has no IOMMU, so each scanout buffer is physically contiguous CMA.
	#                                          The inner panel alone needs 16 MB per buffer (1840x2208x4);
	#                                          the default 32 MB left kmscon unable to allocate it
	#                                          ("Failed to create dumb of 16252928 bytes") and the inner
	#                                          display stayed blank.
	# video=DSI-1:d: fleet units light only the OUTER panel. DSI-1 is the inner ana6707: forced off,
	#                                          kmscon never drives it and the panel driver blanks it as
	#                                          unclaimed (the low-power, ~7C-cooler state). Drop this on a
	#                                          bench unit to get the login console on the inner display too
	#                                          (verified working with cma=128M).
	$(MKBOOTIMG) \
		--kernel $(KERNEL_BUILD_DIR)/arch/arm64/boot/Image.lz4 \
		--cmdline "earlycon=exynos4210,mmio32,0x10A00000 root=/dev/mapper/rootfs rw firmware_class.path=/vendor/firmware kvm-arm.mode=nvhe loglevel=4 clk_ignore_unused reboot=warm udev.event_timeout=20 log_buf_len=8M cma=128M video=DSI-1:d watchdog.stop_on_reboot=0 oops=panic dyndbg=\"func handle_port_status +p; file xhci-hub.c +p; file hub.c +p\"" \
		--header_version 4 \
		-o boot/boot.img \
		--pagesize 2048 \
		--os_version 15.0.0 \
		--os_patch_level 2025-02
	just mount_rootfs
	sudo $(MKBOOTIMG) \
		--ramdisk_name "" \
		--vendor_ramdisk_fragment $(INITRAMFS_PATH) \
		--dtb $(KERNEL_BUILD_DIR)/$(KERNEL_DTB) \
		--header_version 4 \
		--vendor_boot boot/vendor_boot.img \
		--pagesize 2048 \
		--os_version 15.0.0 \
		--os_patch_level 2025-02
	just unmount_rootfs
	touch $@

clean_image:
	just unmount_rootfs
	rm -f $(ROOTFS_IMG)
	# .install_mesa is a cheap sysroot re-copy → drop it so it re-runs. .build_mesa
	# (the ~1hr build cache) is deliberately PRESERVED here, like .build_kernel.
	rm -f .create_image .debootstrap .install_vendor_firmware .install_packages .install_kernel .install_initramfs .install_mesa .build_boot

clean: clean_image
	rm -f boot/boot.img boot/vendor_boot.img
	sudo rm -rf rootfs/unpack

# Drop the cached open-GPU Mesa build (forces a full rebuild next `just all`).
clean_mesa:
	rm -rf $(MESA_DIR)
	rm -f .build_mesa .install_mesa
