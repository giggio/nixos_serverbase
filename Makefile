.SECONDARY:
.SUFFIXES:
SHELL=bash
ifndef VMS_DIR
  $(error VMS_DIR is undefined)
endif

# Where this Makefile lives, which is not where make was started from when a superproject includes it. Read once,
# here, because $(MAKEFILE_LIST) grows with every include and its last word stops being this file after the first one.
serverbase_dir := $(dir $(lastword $(MAKEFILE_LIST)))

# Include help system
include $(serverbase_dir)help.mk

nix_deps := $(shell { git ls-files --cached --modified --others --exclude-standard --deduplicate & git submodule foreach --recursive -q 'git ls-files --cached --modified --others --exclude-standard --deduplicate | sed "s,^,$$displaypath/,"'; } | sort | uniq | grep -v -e '^\..*' -e '.*\.md' -e Makefile -e '.*\.mk' | while IFS= read -r f; do [ -e "$$f" ] && echo "$$f"; done)
define vm_count
$(shell find $(VMS_DIR) -type d -name '$(1)*' -printf '%f\n' | sed 's/$(1)//' | sort --general-numeric-sort | tail -n-1)
endef
out_dir := out
out_dir_stamp := $(out_dir)/.stamp
out_nix_dir := $(out_dir)/nix
out_nix_dir_stamp := $(out_nix_dir)/.stamp
out_vm_dir := $(out_nix_dir)/vm
out_vm_dir_stamp := $(out_vm_dir)/.stamp
out_iso_dir := $(out_nix_dir)/iso
out_iso_dir_stamp := $(out_iso_dir)/.stamp
out_img_dir := $(out_nix_dir)/img
out_img_dir_stamp := $(out_img_dir)/.stamp
out_system_dir := $(out_nix_dir)/system
out_system_dir_stamp := $(out_system_dir)/.stamp
out_disks_dir := $(out_dir)/disks
out_disks_dir_stamp := $(out_disks_dir)/.stamp
result_dir := $(out_dir)/.result
result_nix_dir := $(result_dir)/nix
result_vm_dir := $(result_nix_dir)/vm
result_iso_dir := $(result_nix_dir)/iso
result_img_dir := $(result_nix_dir)/img
result_system_dir := $(result_nix_dir)/system

.PHONY: default help cache_systems $(out_dir) $(out_nix_dir) $(out_iso_dir) $(out_img_dir) $(out_system_dir)

machines_details := $(shell nix run .#list_machines)
machines := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^machines ' | sed 's/^machines //'); do printf '%s ' "$$x"; done)
vm_files := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^machines ' | sed 's/^machines //'); do printf '$(out_vm_dir)/run-%s-vm ' "$$x"; done)
vm_file_stamps := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^machines ' | sed 's/^machines //'); do printf '$(out_vm_dir)/.run-%s-vm.stamp ' "$$x"; done)
img_files := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^imgs ' | sed 's/^imgs //'); do printf '$(out_img_dir)/%s.img.zst ' "$$x"; done)
img_file_stamps := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^imgs ' | sed 's/^imgs //'); do printf '$(out_img_dir)/.%s.img.zst.stamp ' "$$x"; done)
iso_files := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^isos ' | sed 's/^isos //'); do printf '$(out_iso_dir)/%s.iso ' "$$x"; done)
iso_file_stamps := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^isos ' | sed 's/^isos //'); do printf '$(out_iso_dir)/.%s.iso.stamp ' "$$x"; done)
machine_systems := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^machines ' | sed 's/^machines //'); do printf '$(out_system_dir)/%s ' "$$x"; done)
machine_system_stamps := $(shell for x in $$(echo "$(machines_details)" | sed 's/|/\n/g' | grep '^machines ' | sed 's/^machines //'); do printf '$(out_system_dir)/.%s.stamp ' "$$x"; done)
architecture := $(shell uname -m)

out_disk_dir := $(out_dir)/disks
secrets_qcow2 := $(out_disk_dir)/secret-disk.qcow2
empty_qcow2 := $(out_disk_dir)/empty.qcow2

vms_dir := $(shell echo $$VMS_DIR)
up_if := $(shell up_if=$$(comm -12 <(ip -br link show up | awk '{ print $$1 }' | sort) <(for f in /sys/class/net/*/device; do echo $$f | awk -F/ '{ print $$5 }'; done | sort) | head -n1); if [ -z "$$up_if" ]; then echo "no network interface is up"; exit 1; else echo "$$up_if"; fi)

### Global Commands
## Clean all artifacts
clean:
	rm -rf "$(out_dir)" "$(result_dir)" result

## Print build dependencies
deps:
	@echo "These are the make build deps: $(nix_deps)"

### Build Artifacts

# The .stamp file is necessary because otherwise the timestamp of the run-...-vm file is the same as the
# timestamp of the nix build, which is unix time, 1-1-1970
# and making other targets depend on the run-...-vm file would always rebuild everything.
# With the stamp file we have a file that has the correct date.
$(out_vm_dir)/.run-%-vm.stamp: $(nix_deps)
	nix build $(nix_flags) .#$*$(subst _,,$(architecture))vm --print-build-logs --keep-going --out-link "$(result_vm_dir)/"
	mkdir -p "$(out_vm_dir)"
	ln -sf "$$(realpath "$(result_vm_dir)/"run*)" "$(out_vm_dir)/run-$*-vm"
	touch --date=@$$(stat -c '%Y' "$(out_vm_dir)/run-$*-vm") "$@"
	rm -rf "$(result_dir)"

## Builds the vm files
$(vm_files): $(out_vm_dir)/run-%-vm: $(out_vm_dir)/.run-%-vm.stamp;

# See the comment above about the .stamp file
#
# Age keys. Each machine has its own (`gmktec1.agekey`, `pi4.agekey`, ...) so that a stolen server decrypts only its own
# secrets; `server.agekey` is the shared key that predates the split and is still the fallback for any machine that does not
# have one yet - which is the normal case when this Makefile runs standalone. Base machine names only: a `dev` variant
# shares its production machine's key, because it decrypts the same files.
#
# Where the keys come from is the caller's business. Standalone, the targets read them from `sops_key_dir`. When a
# superproject sets `sops_key_cmd`, `sops_key_dir` is not used: every recipe that needs keys makes a directory of its
# own on tmpfs, runs `$(sops_key_cmd) <dir> <machine>...` to fill it, and removes it when it ends, however it ends. No
# key outlives the recipe that needed it, at the cost of fetching the keys again on every run.
sops_key_dir ?= $(HOME)/.config/nixos-secrets
sops_key_cmd ?=
sops_base_machines := $(sort $(patsubst %dev,%,$(machines)))
# Shell, for a recipe: sets `keys` to the directory to read the keys of the machines in $(1) from, and `keys_cleanup`
# to what removes it. It sets the EXIT trap too, so a recipe that sets its own trap afterwards must run
# `$$keys_cleanup` in it.
sops_fetch_keys = $(if $(sops_key_cmd),keys="$$(mktemp -d -p "/run/user/$$(id -u)" sops-keys.XXXXXX)"; keys_cleanup="rm -rf --one-file-system $$keys"; trap "$$keys_cleanup" EXIT; $(sops_key_cmd) "$$keys" $(1);,keys="$(sops_key_dir)"; keys_cleanup=:;)

# Root LUKS passphrases, for a machine that is INSTALLED from the ISO with an encrypted root. Optional and normally
# absent: nothing here creates one, the real gmktec1 gets its container by in-place conversion rather than by
# installing, and a dev VM falls back to the public well-known passphrase in provision-luks-key.sh. Drop
# `<machine>.lukskey` (or the shared `luks.key`) next to the age keys and the installer picks it up off the same
# disk, which is also how a real machine is reinstalled: same file, on the USB stick.
$(out_img_dir)/.%.img.zst.stamp: $(nix_deps)
	nix build $(nix_flags) .#$*_img --print-build-logs --keep-going --out-link "$(result_img_dir)/"
	mkdir -p "$(out_img_dir)"
	# opi4pro images are UNATTENDED INSTALLERS that decrypt the private cache address with sops (see
	# modules/setup-opi4pro.nix). Two things are injected here, straight into the image's ext4 root (partition 2), AFTER the
	# lean image is built (decompress -> scripts/ext4-copy-in.sh -> recompress); every other image keeps the cheap
	# symlink-to-store path:
	#   1. The age key that unlocks the secrets. It must NEVER pass through nix - it would end up world-readable in the store.
	#   2. The flake SOURCE at /etc/nixos, which nixos-install installs from. The flake pins its inputs as `git+file:`
	#      references in flake.lock, so /etc/nixos must be a REAL git tree - both the top-level repo and every submodule need
	#      their `.git`. We stage the tracked working tree (`git ls-files --recurse-submodules`) and then add the git dirs,
	#      discovered generically (no hardcoded paths, so this Makefile stays valid standalone or included from any superproject):
	#      the top-level one via `git rev-parse --git-dir`, and each submodule's via `git submodule foreach --recursive`. These
	#      are tiny (~6 MB); the multi-GB `out`/artifacts are untracked and never staged, so no `git clean`/`gc` is needed. A
	#      submodule's `.git` is usually a pointer FILE into the superproject's `.git/modules/...`, which rides along inside the
	#      top-level `.git` we copied, so the pointers still resolve. The whole tree must land owned by root: the installer
	#      runs nixos-install as ROOT, and nix's libgit2 refuses a repo whose path is not owned by the current user.
	#      ext4-copy-in.sh writes everything as root, without needing root itself.
	#      One fix-up before packing: a superproject flake pins its submodule inputs by the BUILD host's absolute path (e.g.
	#      `git+file:/home/user/.../nixos_serverbase`), which does not exist on the target. So in the staged flake.nix (if any -
	#      the submodule alone has none) we rewrite that path - the working tree's top level from `git rev-parse --show-toplevel`
	#      - to /etc/nixos, where the tree now lives. flake.lock needs no edit: a git+file lock is content-addressed, so nix
	#      re-locks the input from the new local path to the SAME narHash -> same derivation -> still a cache hit.
	case "$*" in \
	  *boot) \
	    : "BOOT-ONLY card image (modules/setup-opi4pro-boot-image.nix): no ext4 root to inject into, and nothing to inject -"; \
	    : "it reinstalls nothing, so it needs neither the age key nor the flake source. Must be matched BEFORE opi4pro* below."; \
	    ln -sf "$$(realpath "$(result_img_dir)/$*.img.zst")" "$(out_img_dir)/$*.img.zst"; \
	    ;; \
	  opi4pro*) \
	    $(call sops_fetch_keys,$(patsubst %dev,%,$*)) \
	    agekey="$$keys/$(patsubst %dev,%,$*).agekey"; \
	    [ -f "$$agekey" ] || agekey="$$keys/server.agekey"; \
	    echo "Injecting sops age key ($$agekey) and flake source into $* installer image..."; \
	    test -f "$$agekey" || { echo "ERROR: missing $$agekey" >&2; exit 1; }; \
	    zstd -d -f -o "$(out_img_dir)/$*.img" "$(result_img_dir)/$*.img.zst"; \
	    chmod +w "$(out_img_dir)/$*.img"; \
	    export staging="$$(mktemp -d)"; \
	    key_dir="$$(mktemp -d -p "/run/user/$$(id -u)")"; \
	    install -m 0400 "$$agekey" "$$key_dir/server.agekey"; \
	    mkdir -p "$$staging/nixos"; \
	    git ls-files --recurse-submodules -z | tar --null -T - -cf - | tar -C "$$staging/nixos" -xf -; \
	    cp -a "$$(git rev-parse --git-dir)" "$$staging/nixos/.git"; \
	    git submodule foreach --recursive --quiet 'cp -a .git "$$staging/nixos/$$displaypath/.git"'; \
	    top="$$(git rev-parse --show-toplevel)"; \
	    if [ -f "$$staging/nixos/flake.nix" ]; then \
	      esc_top="$${top//./\\.}"; \
	      sed -i "s#git+file:$$esc_top#git+file:/etc/nixos#g" "$$staging/nixos/flake.nix"; \
	    fi; \
	    $(serverbase_dir)scripts/ext4-copy-in.sh "$(out_img_dir)/$*.img" 2 "$$key_dir/server.agekey" /etc/sops/age/server.agekey \
	      && $(serverbase_dir)scripts/ext4-copy-in.sh "$(out_img_dir)/$*.img" 2 "$$staging/nixos" /etc/nixos; \
	    copied=$$?; \
	    rm -rf "$$staging" "$$key_dir"; \
	    [ "$$copied" -eq 0 ] || exit "$$copied"; \
	    zstd -f -o "$(out_img_dir)/$*.img.zst" "$(out_img_dir)/$*.img"; \
	    rm -f "$(out_img_dir)/$*.img"; \
	    ;; \
	  *) \
	    ln -sf "$$(realpath "$(result_img_dir)/$*.img.zst")" "$(out_img_dir)/$*.img.zst"; \
	    ;; \
	esac
	touch --date=@$$(stat -c '%Y' "$(out_img_dir)/$*.img.zst") "$@"
	rm -rf "$(result_dir)"

## Builds the image files
$(img_files): $(out_img_dir)/%.img.zst: $(out_img_dir)/.%.img.zst.stamp;

# See the comment above about the .stamp file
$(out_iso_dir)/.%.iso.stamp: $(nix_deps)
	nix build $(nix_flags) .#$*_iso --print-build-logs --keep-going --out-link "$(result_iso_dir)/"
	mkdir -p "$(out_iso_dir)"
	ln -sf "$$(realpath "$(result_iso_dir)/$*.iso")" "$(out_iso_dir)/$*.iso"
	touch --date=@$$(stat -c '%Y' "$(out_iso_dir)/$*.iso") "$@"
	rm -rf "$(result_dir)"

## Builds the ISO files
$(iso_files): $(out_iso_dir)/%.iso: $(out_iso_dir)/.%.iso.stamp;

## Builds one install ISO, compressed lightly, and discards it: shows that the installer builds, in minutes instead of an hour
build_iso_fast_%:
	nix build $(nix_flags) .#$*_iso_fast --print-build-logs --keep-going --no-link

## Builds a boot-only SD card image from a running board's generations, read over ssh (read-only on the board).
## Usage: make boot_card_<machine> BOARD=<ssh target>; writes out/nix/img/<machine>boot-card-<date>.img.zst
boot_card_%:
	@test -n "$(BOARD)" || { echo "ERROR: BOARD=<ssh target of the running board> is required" >&2; exit 1; }
	nix build $(nix_flags) .#$*boot_card --print-build-logs --out-link "$(result_dir)/boot_card_$*"
	mkdir -p "$(out_img_dir)"
	"$(result_dir)/boot_card_$*/bin/opi4pro-boot-card" "$(BOARD)" "$(out_img_dir)/$*boot-card-$$(date +%Y%m%d-%H%M%S).img.zst"

# See the comment above about the .stamp file
$(out_system_dir)/.%.stamp: $(nix_deps)
	nix build $(nix_flags) .#nixosConfigurations.$*.config.system.build.toplevel --print-build-logs --keep-going --out-link "$(result_system_dir)/$*"
	mkdir -p "$(out_system_dir)"
	rm -f "$(out_system_dir)/$*"
	ln -sf "$$(realpath "$(result_system_dir)/$*")" "$(out_system_dir)/$*"
	touch --date=@$$(stat -c '%Y' "$(out_system_dir)/$*") "$@"
	rm -rf "$(result_dir)"

## Builds the systems files
$(machine_systems): $(out_system_dir)/%: $(out_system_dir)/.%.stamp;

## Create the qcow2 disk that holds the nixos secret keys
#
# One disk serves every VM, so it carries every machine's key rather than one machine's: install-sops-key.sh looks for
# `<machine>.agekey` first and only then `server.agekey`, so each VM picks its own out of the same disk. Only keys named
# after a machine in this flake are uploaded - never `pc.agekey` or the offline recovery key, which have no business on a
# VM disk. A missing per-machine key is not an error; the machine just falls back to the shared one.
#
# Rebuilt when the recipients in .sops.yaml change: a disk made before a key rotation holds keys that no secret is
# encrypted to any more, and every VM made from it boots with no secret at all (sops-install-secrets: "0 successful
# groups required, got 0"), while make calls the disk up to date.
$(secrets_qcow2): .sops.yaml
	@echo "Creating secrets qcow2 $@..."
	@set -eu; \
	  $(call sops_fetch_keys,$(sops_base_machines)) \
	  root_dir="$$(mktemp -d -p "/run/user/$$(id -u)")"; \
	  trap 'rm -rf "$$root_dir"; '"$$keys_cleanup" EXIT; \
	  mkdir "$$root_dir/nixos-secrets"; \
	  copied=0; \
	  for key in $(foreach m,$(sops_base_machines),$$keys/$(m).agekey) $$keys/server.agekey; do \
	    [ -f "$$key" ] || continue; \
	    install -m 0400 "$$key" "$$root_dir/nixos-secrets/"; \
	    copied=$$((copied + 1)); \
	  done; \
	  test "$$copied" -gt 0 || { echo "ERROR: no age keys found in $$keys" >&2; exit 1; }; \
	  for key in $(foreach m,$(sops_base_machines),$$keys/$(m).lukskey) $$keys/luks.key; do \
	    [ -f "$$key" ] || continue; \
	    install -m 0400 "$$key" "$$root_dir/nixos-secrets/"; \
	    echo "Copying root passphrase $$(basename "$$key") to $@"; \
	  done; \
	  echo "Copying $$copied age key(s) to $@"; \
	  $(serverbase_dir)scripts/create-disk.sh $@ 4M secrets "$$root_dir"

$(empty_qcow2):
	@echo "Creating empty qcow2 $@..."
	mkdir -p "$$(dirname "$@")"
	qemu-img create -f qcow2 "$@" 48G

# Not through the machines' own stamps, which would evaluate and build them one after the other: this evaluates them side
# by side, packed by memory like `eval`, and hands every derivation to one `nix build`, so nix's max-jobs has all the
# machines' builds to choose from. The evaluators have exited by then. It writes the machines' stamps as their own rule
# does, so that one finds its work done.
$(out_system_dir_stamp): $(nix_deps)
	@set -euo pipefail; \
	mkdir -p "$(out_system_dir)"; \
	plans="$$(mktemp -d)"; trap 'rm -rf "$$plans"' EXIT; \
	evaluate_machine() { \
	  nix eval $(nix_flags) --raw ".#nixosConfigurations.$$1.config.system.build.toplevel.drvPath" > "$$plans/$$1" \
	    || { rm -f "$$plans/$$1"; echo "FAILED to evaluate $$1" >&2; }; \
	}; \
	$(pack_jobs); \
	echo "evaluating $(words $(machines)) machines"; \
	pack_jobs evaluate_machine $(eval_jobs) "$(check_memory)" < <(for machine in $(machines); do \
	  echo "$$machine $(eval_overhead)"; \
	done); \
	drvs=(); \
	for machine in $(machines); do \
	  [ -s "$$plans/$$machine" ] || exit 1; \
	  drvs+=("$$(cat "$$plans/$$machine")^out"); \
	done; \
	nix build "$${drvs[@]}" --print-build-logs --keep-going --no-link; \
	for machine in $(machines); do \
	  ln -sfn "$$(nix-store --query --outputs "$$(cat "$$plans/$$machine")")" "$(out_system_dir)/$$machine"; \
	  touch "$(out_system_dir)/.$$machine.stamp"; \
	done; \
	touch "$@"
## Builds all systems
$(out_system_dir) $(out_system_dir)/: $(out_system_dir_stamp)

$(out_iso_dir_stamp): $(iso_file_stamps)
	touch "$@"
## Builds all ISOs
$(out_iso_dir) $(out_iso_dir)/: $(out_iso_dir_stamp)

$(out_img_dir_stamp): $(img_file_stamps)
	touch "$@"
## Builds all images
$(out_img_dir) $(out_img_dir)/: $(out_img_dir_stamp)

$(out_vm_dir_stamp): $(vm_file_stamps)
	touch "$@"
## Builds all VM filestems
$(out_vm_dir) $(out_vm_dir)/: $(out_vm_dir_stamp)

$(out_nix_dir_stamp): $(out_system_dir_stamp) $(out_iso_dir_stamp) $(out_img_dir_stamp) $(out_vm_dir_stamp)
	touch "$@"
## Buils all nix artifacts
$(out_nix_dir) $(out_nix_dir)/: $(out_nix_dir_stamp)

$(out_disks_dir_stamp): $(empty_qcow2) $(secrets_qcow2)
	touch "$@"
## Buils all disks
$(out_disks_dir) $(out_disks_dir)/: $(out_disks_dir_stamp)

$(out_dir_stamp): $(out_nix_dir_stamp) $(out_disks_dir_stamp)
	touch "$@"
## Build the output directory
$(out_dir) $(out_dir)/: $(out_dir_stamp)

## Build all artifacts
all: $(out_dir)

create_and_start_from_iso_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'create_and_start_from_iso_%s ' "$$x"; done)
create_and_start_from_iso_%: vm_name=$*$(shell expr $(call vm_count,$*) + 1)
create_and_start_from_iso_%: vm_dir=$(VMS_DIR)/$(vm_name)
create_and_start_from_iso_%: TMPDIR:=$(shell mktemp -d nix-vm.XXXXXXXXXX --tmpdir)
create_and_start_from_iso_%: disk_path=$(vm_dir)/$(vm_name).qcow2
create_and_start_from_iso_%: vm_memory_mib=$(shell echo $$(( $$(nix run $(nix_flags) --offline .#machine_$* | jq -r '.vmMemorySize // 4') * 1024 )))
create_and_start_from_iso_%:
### VM Management
## Create and starts a new VM that does not yet have an installation and will be installed via ISO (slower)
$(create_and_start_from_iso_machines): create_and_start_from_iso_%: $(out_iso_dir)/%.iso $(out_iso_dir)/.%.iso.stamp $(secrets_qcow2) $(empty_qcow2)
	@echo -e "VM is \e[32m$(vm_name)\e[0m (at \e[32m$(vm_dir)\e[0m)"
	mkdir -p "$(vm_dir)"
	cp $(secrets_qcow2) "$(vm_dir)/secret-disk.qcow2"
	cp $(empty_qcow2) $(disk_path)
	mkdir -p "$(TMPDIR)/xchg"
# THE SECURE BUILD OF THE FIRMWARE, and its matching variable store. qemu ships two builds of edk2 side by side
# and only this one can enrol Secure Boot keys; the other was the right default until gmktec1 started needing
# lanzaboote rehearsed. The vars have to come from the SAME build as the code, which is why they are no longer
# taken from OVMFFull - a mismatched pair is a firmware that will not boot.
#
# A blank variable store is a firmware in SETUP MODE, which is what lets a VM enrol our PK/KEK/db with nobody
# pressing anything. It also throws away the firmware's boot entries, so OVMF falls back to the removable-media
# path, EFI/BOOT/BOOTX64.EFI, which is where the boot loader installs itself anyway.
	cp --no-preserve=mode "$$(realpath $$(dirname $$(realpath $$(which qemu-system-x86_64)))/../share/qemu)/edk2-i386-vars.fd" "$(vm_dir)/ovmf_vars_$(vm_name).fd"
	cp --no-preserve=mode "$$(realpath $$(dirname $$(realpath $$(which qemu-system-x86_64)))/../share/qemu)/edk2-x86_64-secure-code.fd" $(vm_dir)/edk2-x86_64-code.fd
	cp $(serverbase_dir)start-tpm.sh "$(vm_dir)"
	@echo -e "Stop the VM when the installation is done and then run with \e[32mmake start_$*\e[0m."
	@echo -e "Writing start file at \e[32m$(vm_dir)/run-$*-vm\e[0m."
	@echo "#!/usr/bin/env bash\n\
	mkdir -p "$(TMPDIR)/xchg" \n\
	"$(vm_dir)"/start-tpm.sh "$(vm_dir)" \n\
	qemu-system-x86_64 -machine type=q35,smm=on -machine accel=kvm -cpu max \\\n\
	  -global driver=cfi.pflash01,property=secure,value=on \\\n\
	  -name $* \\\n\
	  -m $(vm_memory_mib) \\\n\
	  -smp 4 \\\n\
	  -nographic \\\n\
	  -enable-kvm \\\n\
	  -drive if=pflash,format=raw,unit=0,file="$(vm_dir)/edk2-x86_64-code.fd",readonly=on \\\n\
	  -drive if=pflash,format=raw,unit=1,file="$(vm_dir)/ovmf_vars_$(vm_name).fd" \\\n\
	  -device virtio-rng-pci \\\n\
	  -netdev user,id=mynet0,ipv6=off,hostfwd=tcp::8888-:80,hostfwd=tcp::4443-:443,hostfwd=tcp::2222-:22,"\$$QEMU_NET_OPTS" \\\n\
	  -device virtio-net-pci,netdev=mynet0,mac=52:54:00:CA:FE:EE \\\n\
	  -virtfs local,path=$(TMPDIR)/xchg,security_model=none,mount_tag=shared \\\n\
	  -virtfs local,path=$(TMPDIR)/xchg,security_model=none,mount_tag=xchg \\\n\
	  -blockdev driver=file,filename="$(disk_path)",node-name=file1 \\\n\
	  -blockdev driver=qcow2,file=file1,node-name=hd0 \\\n\
	  -blockdev driver=file,filename=$(vm_dir)/secret-disk.qcow2,node-name=secretsfile \\\n\
	  -blockdev driver=qcow2,file=secretsfile,node-name=hd_secrets \\\n\
	  -device nvme,id=nvme0,serial=1234 \\\n\
	  -device nvme-ns,drive=hd0,nsid=1,bus=nvme0 \\\n\
	  -device nvme-ns,drive=hd_secrets,nsid=2,bus=nvme0 \\\n\
	  -chardev socket,id=serialsock,path=/tmp/$(vm_name).sock,server=on,wait=off,logfile=$(vm_dir)/console.log,logappend=on \\\n\
	  -serial chardev:serialsock \\\n\
	  -chardev socket,id=chrtpm,path="$(vm_dir)/swtpm/socket.ctrl" \\\n\
	  -tpmdev emulator,id=tpm_dev_0,chardev=chrtpm \\\n\
	  -device tpm-tis,tpmdev=tpm_dev_0 \\\n\
	  \$$QEMU_OPTS" > "$(vm_dir)/run-$*-vm"
	sed -i 's/\\n/\n/g' "$(vm_dir)/run-$*-vm"
	chmod +x "$(vm_dir)/run-$*-vm"
	if ps | grep [q]emu &>/dev/null; then echo "There is already a VM running" && exit 1; fi
	rm -f /tmp/$(vm_name).sock
	$(serverbase_dir)start-tpm.sh "$(vm_dir)"
	zellij run --name $(vm_name) --close-on-exit --floating -y0 -x80% --height=20% -- env PATH="$$PATH" \
	  qemu-system-x86_64 -machine type=q35,smm=on -machine accel=kvm -cpu max \
	    -global driver=cfi.pflash01,property=secure,value=on \
	    -name $* \
	    -m $(vm_memory_mib) \
	    -enable-kvm \
	    -cdrom $$(realpath "$(out_iso_dir)/$*.iso") \
	    -boot order=c,once=d \
	    -smp 4 \
	    -nographic \
	    -drive if=pflash,format=raw,unit=0,file="$(vm_dir)/edk2-x86_64-code.fd",readonly=on \
	    -drive if=pflash,format=raw,unit=1,file="$(vm_dir)/ovmf_vars_$(vm_name).fd" \
	    -device virtio-rng-pci \
	    -netdev user,id=mynet0,ipv6=off,hostfwd=tcp::8888-:80,hostfwd=tcp::4443-:443,hostfwd=tcp::2222-:22,"$$QEMU_NET_OPTS" \
	    -device virtio-net-pci,netdev=mynet0,mac=52:54:00:CA:FE:EE \
	    -virtfs local,path=$(TMPDIR)/xchg,security_model=none,mount_tag=shared \
	    -virtfs local,path=$(TMPDIR)/xchg,security_model=none,mount_tag=xchg \
	    -blockdev driver=file,filename="$(disk_path)",node-name=file1 \
	    -blockdev driver=qcow2,file=file1,node-name=hd0 \
	    -device nvme,id=nvme0,serial=1234 \
	    -device nvme-ns,drive=hd0,nsid=1,bus=nvme0 \
	    -blockdev driver=file,filename=$(vm_dir)/secret-disk.qcow2,node-name=secretsfile \
	    -blockdev driver=qcow2,file=secretsfile,node-name=hd_secrets \
	    -device nvme,id=nvme1,serial=4567 \
	    -device nvme-ns,drive=hd_secrets,nsid=1,bus=nvme1 \
	    -chardev socket,id=serialsock,path=/tmp/$(vm_name).sock,server=on,wait=off,logfile=$(vm_dir)/console.log,logappend=on \
	    -serial chardev:serialsock \
	    -chardev socket,id=chrtpm,path="$(vm_dir)/swtpm/socket.ctrl" \
	    -tpmdev emulator,id=tpm_dev_0,chardev=chrtpm \
	    -device tpm-tis,tpmdev=tpm_dev_0 \
	    $$QEMU_OPTS
	zellij action toggle-floating-panes
	$(MAKE) connect_$*

create_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'create_%s ' "$$x"; done)
create_%: vm_name=$*$(shell expr $(call vm_count,$*) + 1)
create_%: vm_dir=$(VMS_DIR)/$(vm_name)
## Create a new VM
$(create_machines): create_%: $(out_vm_dir)/run-%-vm $(out_vm_dir)/.run-%-vm.stamp $(secrets_qcow2)
	@echo -e "VM is \e[32m$(vm_name)\e[0m (at \e[32m$(vm_dir)\e[0m)"
	mkdir -p "$(vm_dir)"
	cp $(secrets_qcow2) "$(vm_dir)/secret-disk.qcow2"
	nix run $(nix_flags) --offline .#machine_$* | jq -r '(.extraDisks // [])[]' | nl -s'|' -w1 | while read -r disk; do qemu-img create -f qcow2 $(vm_dir)/disk"$$(echo "$$disk" | cut -d'|' -f1)".qcow2 "$$(echo "$$disk" | cut -d'|' -f2)G"; done
	cp $(out_vm_dir)/run-$*-vm "$(vm_dir)/run-$*-vm"
	command="$$(nix eval $(nix_flags) .#nixosConfigurations.$*$(subst _,,$(architecture))vm.config.setup.vm.extraCreateCommands --raw)" && cd "$(vm_dir)" && echo "Running: $$command" && source <(echo "$$command")
	sed -i  \
	  -e '3r '<(nix eval $(nix_flags) .#nixosConfigurations.$*$(subst _,,$(architecture))vm.config.setup.vm.extraStartCommands --raw) \
	  -e '3i export VM_NAME="$(vm_name)"' \
	  -e '3i export VM_DIR="$(vm_dir)"' \
	  -e '3i export NIX_DISK_IMAGE="$(vm_dir)/$(vm_name).qcow2"' \
	  -e '3i export NIX_EFI_VARS="$(vm_dir)/$(vm_name)-efi-vars.fd"' \
	  -e '3i export NIX_SWTPM_DIR="$(vm_dir)/swtpm"' \
	  "$(vm_dir)/run-$*-vm"

create_and_start_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'create_and_start_%s ' "$$x"; done)
## Create, starts and connect to a new VM
$(create_and_start_machines): create_and_start_%: create_% start_%

# Reusable preamble shared by the VM start recipes: announce the VM, fail if it does not exist
# or if another VM is already running, and clear any stale serial socket. Relies on the target
# specific $(vm_name)/$(vm_dir) variables and the $* stem, so it is only valid in a start_% recipe.
define vm_start_preamble
@echo -e "VM is \e[32m$(vm_name)\e[0m (at \e[32m$(vm_dir)\e[0m)"
if [ "$*" == "$(vm_name)" ]; then echo "No VMs found" && exit 1; fi
if ps | grep [q]emu &>/dev/null; then echo "There is already a VM running" && exit 1; fi
rm -f /tmp/$(vm_name).sock
endef

start_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'start_%s ' "$$x"; done)
start_%: vm_name=$*$(call vm_count,$*)
start_%: vm_dir=$(VMS_DIR)/$(vm_name)
## Start and connects the last existing VM (holds the terminal on the serial console, needs zellij)
# `zellij run` starts the command from the zellij SERVER's environment, not from the shell that ran make - which
# is why PATH has always been threaded through by hand here. QEMU_OPTS and QEMU_NET_OPTS need exactly the same
# treatment: the generated run script reads both, so without this `QEMU_NET_OPTS=... make start_x` sets a
# variable the qemu process never sees, and an extra port forward silently does nothing. start_detached_% below
# does not need it - setsid inherits the caller's environment.
$(start_machines): start_%:
	$(vm_start_preamble)
	zellij run --name $(vm_name) --close-on-exit --floating -y0 -x80% --height=20% -- env PATH="$$PATH" QEMU_OPTS="$$QEMU_OPTS" QEMU_NET_OPTS="$$QEMU_NET_OPTS" "$(vm_dir)/run-$*-vm"
	zellij action toggle-floating-panes
	$(MAKE) connect_$*

start_detached_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'start_detached_%s ' "$$x"; done)
start_detached_%: vm_name=$*$(call vm_count,$*)
start_detached_%: vm_dir=$(VMS_DIR)/$(vm_name)
start_detached_%: monitor_sock=/tmp/$(vm_name)-monitor.sock
## Start the last existing VM detached: no serial console, no TTY, no zellij, returns immediately.
## The qemu monitor is put on a unix socket (freeing stdio) so stop_% can power it down; connect over ssh (vm.localhost) or with connect_% for the serial console.
$(start_detached_machines): start_detached_%:
	$(vm_start_preamble)
	rm -f $(monitor_sock)
	setsid --fork env PATH="$$PATH" QEMU_OPTS='-monitor unix:$(monitor_sock),server,nowait' "$(vm_dir)/run-$*-vm" </dev/null >"$(vm_dir)/$(vm_name).log" 2>&1
	@echo -e "VM \e[32m$(vm_name)\e[0m started detached."
	@echo "  wait for boot : make wait_$* (dumps the console log if it never comes up)"
	@echo "  console log   : $(vm_dir)/console.log (read with: make console_$*)"
	@echo "  serial socket : /tmp/$(vm_name).sock (attach with: make connect_$*)"
	@echo "  qemu monitor  : $(monitor_sock) (stop with: make stop_$*)"
	@echo "  qemu stderr   : $(vm_dir)/$(vm_name).log"
	@echo "  ssh           : ssh vm.localhost (host port 2222 -> guest 22)"

stop_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'stop_%s ' "$$x"; done)
stop_%: vm_name=$*$(call vm_count,$*)
stop_%: vm_dir=$(VMS_DIR)/$(vm_name)
stop_%: monitor_sock=/tmp/$(vm_name)-monitor.sock
stop_%: serial_sock=/tmp/$(vm_name).sock
## Stop the last existing VM without removing it (graceful ACPI powerdown through the qemu monitor)
# qemu's pid is resolved from the process bound to the serial socket (ss), never from a command-line
# match: the recipe's own shell holds these socket paths in its argv, so pgrep/pkill -f would match
# itself. With a concrete pid, kill -0 gives an unambiguous liveness check.
$(stop_machines): stop_%:
	if [ "$*" == "$(vm_name)" ]; then echo "no VMs found" && exit 1; fi
	pid=$$(ss -xlnp 2>/dev/null | grep -F "$(serial_sock)" | grep -oP 'pid=\K[0-9]+' | head -1); \
	if [ -z "$$pid" ]; then echo "VM $(vm_name) is not running" && exit 0; fi; \
	if [ -S "$(monitor_sock)" ]; then \
	  echo -e "Sending ACPI powerdown to \e[32m$(vm_name)\e[0m (qemu pid $$pid)..."; \
	  echo system_powerdown | socat - UNIX-CONNECT:"$(monitor_sock)" >/dev/null || true; \
	else \
	  echo "No monitor socket for $(vm_name); terminating qemu (pid $$pid)..."; \
	  kill "$$pid" || true; \
	fi; \
	printf "Waiting for VM to power off..."; \
	for i in $$(seq 1 60); do if kill -0 "$$pid" 2>/dev/null; then printf '.'; sleep 1; else echo " done"; break; fi; done; \
	if kill -0 "$$pid" 2>/dev/null; then echo " timeout, killing pid $$pid..."; kill -9 "$$pid" || true; fi
	rm -f "$(monitor_sock)"

# Readiness/diagnostics helpers, meant for unattended use (CI, agents) alongside start_detached_%.
# ssh options are spelled out instead of relying on a host ssh config entry, so this works on any
# machine: VM host keys change on every rebuild, hence no host key checking against localhost.
VM_WAIT_TIMEOUT ?= 180
CONSOLE_LINES ?= +1
# The console log is raw terminal traffic: CRs, colour codes and the cursor-position/OSC chatter
# systemd emits. Strip it for display only - the file on disk stays byte for byte what the VM sent.
strip_ansi := tr -d '\r' | sed -E -e 's/\x1b\][^\x07\x1b]*(\x07|\x1b\\)//g' -e 's/\x1b\[[0-9;:?!]*[ -\/]*[@-~]//g' -e 's/\x1b[=>][0-9]*[a-zA-Z]?//g' -e 's/\x1b[PX^_][^\x1b]*(\x1b\\)?//g'
vm_ssh_port := 2222
vm_ssh_opts := -p $(vm_ssh_port) -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=3 -o LogLevel=ERROR

wait_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'wait_%s ' "$$x"; done)
wait_%: vm_name=$*$(call vm_count,$*)
wait_%: vm_dir=$(VMS_DIR)/$(vm_name)
wait_%: console_log=$(vm_dir)/console.log
## Wait until the last existing VM answers ssh (VM_WAIT_TIMEOUT seconds, default 180).
## On timeout it dumps the tail of the serial console log, so a VM that fails to boot reports why instead of just hanging.
$(wait_machines): wait_%:
	@if [ "$*" == "$(vm_name)" ]; then echo "no VMs found" && exit 1; fi; \
	printf "Waiting for \e[32m$(vm_name)\e[0m to answer ssh on port $(vm_ssh_port)..."; \
	deadline=$$(( $$(date +%s) + $(VM_WAIT_TIMEOUT) )); \
	while [ $$(date +%s) -lt $$deadline ]; do \
	  if ssh $(vm_ssh_opts) 127.0.0.1 true 2>/dev/null; then echo -e " \e[32mready\e[0m"; exit 0; fi; \
	  printf '.'; sleep 2; \
	done; \
	echo -e " \e[31mTIMEOUT\e[0m after $(VM_WAIT_TIMEOUT)s"; \
	echo "--- last 40 lines of $(console_log) ---"; \
	tail -n 40 "$(console_log)" 2>/dev/null | $(strip_ansi) || echo "(no console log found)"; \
	echo "--- end of console log ---"; \
	exit 1

bootstrap_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'bootstrap_%s ' "$$x"; done)
bootstrap_%: vm_name=$*$(call vm_count,$*)
## Bring the last existing VM to a state where its services can actually run.
## A VM is created from nothing, so anything holding state in an encrypted container has nowhere to put it until
## that container exists - and nothing creates one at boot, by design, because init generates a passphrase.
## Idempotent: a VM that already has a container is left alone. Needs the VM up; run wait_<machine> first.
$(bootstrap_machines): bootstrap_%:
	@if [ "$*" == "$(vm_name)" ]; then echo "no VMs found" && exit 1; fi; \
	if ! ssh $(vm_ssh_opts) 127.0.0.1 true 2>/dev/null; then \
	  echo -e "\e[31m$(vm_name) is not answering ssh\e[0m - start it, then 'make wait_$*'"; exit 1; \
	fi; \
	echo -e "Bootstrapping \e[32m$(vm_name)\e[0m..."; \
	ssh $(vm_ssh_opts) 127.0.0.1 bash -s < $(serverbase_dir)vm-bootstrap.sh

console_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'console_%s ' "$$x"; done)
console_%: vm_name=$*$(call vm_count,$*)
console_%: vm_dir=$(VMS_DIR)/$(vm_name)
console_%: console_log=$(vm_dir)/console.log
## Print the serial console log of the last existing VM (whole boot log; CONSOLE_LINES=40 for just the tail).
## Works on a running, a stopped, or a never-booted VM - unlike connect_%, it needs no TTY and does not attach.
$(console_machines): console_%:
	@if [ "$*" == "$(vm_name)" ]; then echo "no VMs found" && exit 1; fi; \
	if ! [ -f "$(console_log)" ]; then echo "no console log at $(console_log) (VM never started, or was created before console logging existed)" && exit 1; fi; \
	tail -n $(CONSOLE_LINES) "$(console_log)" | $(strip_ansi)

connect_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'connect_%s ' "$$x"; done)
connect_%: vm_name=$*$(call vm_count,$*)
connect_%: socket=/tmp/$(vm_name).sock
## Connect to a VM
$(connect_machines): connect_%:
	if [ "$*" == "$(vm_name)" ]; then echo "no VMs found" && exit 1; fi
	printf "Waiting for socket $(socket)..."
	for i in {1..5}; do if ! [ -S $(socket) ]; then printf '.'; sleep 1; else echo done; break; fi; done
	if ! [ -S $(socket) ]; then echo "no socket found" && exit 1; fi
	echo -e "\e[1;32m*** Exit with Ctrl + ] ***\e[0m"
	socat STDIO,raw,echo=0,escape=0x1d UNIX-CONNECT:$(socket)

delete_old_vms_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'delete_old_vms_%s ' "$$x"; done)
delete_old_vms_%: vm_numbers=$(shell find $(VMS_DIR) -type d -name '$(*)*' -printf '%f\n' | sed 's/$*//' | sort --general-numeric-sort)
## Delete old vms. It reads VM directories in the VMs dir and deletes all but the last one.
$(delete_old_vms_machines): delete_old_vms_%:
	if [ $$(echo "$(vm_numbers)" | wc -w) -lt 2 ]; then \
	  echo "No VMs to delete"; \
	else \
	  for vm_number in $$(echo "$(vm_numbers)" | sed 's/ /\n/g' | head -n-1); do \
	    vm=$$(printf '$*%s' "$$vm_number"); \
	    echo "Deleting VM: $$vm"; \
	    rm -rf "$(VMS_DIR)/$$vm"; \
	  done; \
	  printf "VMs left: "; \
	  find $(VMS_DIR) -type d -name '$(*)*' -printf '%f '; \
	fi;

include $(serverbase_dir)checks.mk
include $(serverbase_dir)ci.mk

### Information
## List machines
list_machines:
	@echo "Machines: $(machines)"

## List VMs
list_vms:
	@machines="$(machines)"; \
	machines="$${machines% }"; \
	echo -e "VMs created: \n""$$(find $(VMS_DIR) -maxdepth 1 -type d -regex ".*/\($${machines// /\\|}\)[^/]*" -printf '%f\n' | sort --version-sort)"

## List outputs
list_outputs:
	@echo "VMs:" $(vm_files)
	@echo "ISOs:" $(iso_files)
	@echo "Imgs:" $(img_files)
	@echo "Systems:" $(machine_systems)
	@echo "Disks:" $(empty_qcow2) $(secrets_qcow2)

## Shows flake information
flake_show:
	nix flake show

## Shows build dependencies
nixdeps_show:
	@echo "Build dependencies: $(nix_deps)"

### Others

cache_machines := $(shell for x in $$(echo "$(machines)" | sed 's/ /\n/'); do printf 'cache_%s ' "$$x"; done)
## Push to cache
$(cache_machines): cache_%:
	@echo -e "Pushing cache for machine \e[32m$*\e[0m"
	nix build $(nix_flags) .#nixosConfigurations.$*.config.system.build.toplevel --no-link --print-out-paths | attic push servers --stdin

## Pushes every machine's system closure to the cache - the counterpart of `cache_checks`, and what CI runs after
## building, so the expensive derivations (the opi4pro vendor kernel and U-Boot above all) are pushed even if a later
## step fails. Serial on purpose: these are evaluations and uploads, not builds, so there is nothing to overlap.
cache_systems: $(cache_machines)

.PHONY: update_kernel_stable
## Moves the opi4pro kernel's 6.6 stable pin (version and hash) to kernel.org's newest release, if there is one
update_kernel_stable:
	$(serverbase_dir)scripts/update-kernel-stable.sh $(serverbase_dir)modules/config-physical-opi4pro-common.nix

## Default target (do not use)
default:
	@echo "no default target"
	exit 1
