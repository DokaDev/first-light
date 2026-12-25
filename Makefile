# SPDX-License-Identifier: GPL-2.0-or-later
# Run on the host. Every step runs inside the toolchain container (see ./dev).
DEV := ./dev
VNC_PORT ?= 5901
# Set KVM= (empty) on a machine without /dev/kvm.
KVM ?= $(shell test -w /dev/kvm && echo yes)
FAST := $(if $(KVM),kvm,tcg)
MACHINES := $(if $(KVM),kvm kvm:777 kvm:5120 kvm:256:none kvm:256:std:dirty) tcg tcg:5120 \
    $(if $(KVM),,tcg:777 tcg:256:none tcg:256:std:dirty)

.PHONY: test check image unit breaks measure run clean

# Build, boot once, compare the whole screen.
test: image
	$(DEV) tests/boot_test.py $(FAST)

# Everything: unit tests, both accelerators, several memory sizes, no display, broken kernels.
check: unit image
	$(DEV) tests/boot_test.py $(MACHINES)
	$(DEV) tests/reject_test.py --accel $(FAST)

image:
	$(DEV) tools/build.sh

unit:
	$(DEV) tools/unit.sh

# Break the loader and the probe in one place at a time and compare with the pinned result.
breaks:
	$(DEV) tests/break_test.py --accel $(FAST)

measure: image
	$(DEV) tests/measure.py $(if $(KVM),kvm) tcg

# Look at the screen: VNC on 127.0.0.1 only. Stop with Ctrl-C.
run: image
	@echo "VNC: 127.0.0.1:$(VNC_PORT)"
	DEV_VNC_PORT=$(VNC_PORT) $(DEV) tools/run.sh

clean:
	rm -rf build/run build/reject build/break build/measure build/disk.img build/nonce zig-out .zig-cache
