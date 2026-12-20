# Light build: one clang call per file, no parallel jobs needed.
CC = clang
CFLAGS = -std=c11 -Wall -Wextra -O2 -g -Icore -Ihost -Idevices
B = build

CORE = $(B)/classify.o $(B)/operands.o $(B)/translate.o $(B)/dispatch.o $(B)/mmu.o $(B)/memop.o \
       $(B)/exception.o $(B)/sysreg.o $(B)/machine.o
HOST = $(B)/jit_region.o $(B)/enter.o $(B)/disk.o $(B)/legacy_vmm.o $(B)/legacy_vmm_policy.o $(B)/legacy_dtree.o
DEV = $(B)/pvg_lite.o $(B)/pvg_metal.o $(B)/gicv3.o $(B)/timer.o $(B)/pl011.o $(B)/pl031.o $(B)/cfg.o $(B)/serial.o $(B)/platform.o $(B)/bdif.o $(B)/pcie.o \
      $(B)/virtio.o $(B)/virtio_blk.o $(B)/virtio_net.o $(B)/virtio_input.o $(B)/virtio_snd.o $(B)/virtio_usb.o $(B)/virtio_balloon.o $(B)/xhci.o $(B)/vmapple.o $(B)/aes.o $(B)/pl061.o $(B)/metallib.o
ENGINE = $(CORE) $(HOST)
METAL_LIBS = -framework Foundation -framework QuartzCore -framework Metal -framework IOSurface -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers

TESTS = $(B)/test_classify $(B)/test_jit_region $(B)/test_operands $(B)/test_jit $(B)/test_mem \
        $(B)/test_mmu $(B)/test_exc $(B)/test_devices $(B)/test_dt_fixup $(B)/test_shutdown $(B)/test_legacy_vmm $(B)/test_serial $(B)/test_platform

all: $(TESTS) $(B)/hengevm $(B)/hengevm-ref $(B)/hvsparse

# Mac-only test tool: the same machine with the CPU on Hypervisor.framework, for comparing runs.
$(B)/hengevm-ref: host/hvf_ref.c host/hvf_ref.entitlements $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) host/hvf_ref.c $(ENGINE) $(DEV) -framework Hypervisor $(METAL_LIBS) -o $@
	codesign -s - -f --entitlements host/hvf_ref.entitlements $@

# Mac-only graphics device (ParavirtualizedGraphics.framework, as QEMU uses it).
# Built for an older deployment target: the framework's memory callbacks are
# marked obsolete in macOS 27 without a documented replacement.
$(B)/pvg_metal.o: devices/pvg_metal.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(B)/pvg_mac.o: devices/pvg_mac.m devices/*.h core/*.h host/*.h | $(B)
	$(CC) -fobjc-arc -O2 -g -Wall -mmacosx-version-min=15.2 -Icore -Ihost -Idevices -c $< -o $@

# User-mode NAT for the NIC: Homebrew's libslirp (brew install libslirp).
SLIRP_CFLAGS = $(shell pkg-config --cflags slirp)
SLIRP_LIBS = $(shell pkg-config --libs slirp)
$(B)/net_slirp.o: host/net_slirp.c host/*.h devices/*.h core/*.h | $(B)
	$(CC) $(CFLAGS) $(SLIRP_CFLAGS) -c $< -o $@
$(B)/dns_proxy.o: host/dns_proxy.c host/dns_proxy.h core/machine.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

RB = $(B)/restore
RESTORE_PKGS = libplist-2.0 libusbmuxd-2.0 libimobiledevice-1.0 libimobiledevice-glue-1.0 libtatsu-1.0 libzip libcurl
RESTORE_CFLAGS = -O2 -w -DHAVE_CONFIG_H -Ithird_party/restore_config -Ithird_party -Ithird_party/libusb-1.0 \
                 -Ithird_party/libirecovery/include $(shell pkg-config --cflags $(RESTORE_PKGS) 2>/dev/null)
RESTORE_LIBS = $(shell pkg-config --libs $(RESTORE_PKGS) 2>/dev/null) -lz
IRECV_SRC = third_party/libirecovery/src/libirecovery.c
MUXD_SRC = $(wildcard third_party/usbmuxd/src/*.c)
IDR_SRC = $(wildcard third_party/idevicerestore/src/*.c)
RESTORE_OBJ = $(patsubst third_party/%.c,$(RB)/%.o,$(IRECV_SRC) $(MUXD_SRC) $(IDR_SRC))

# The helper that runs inside macOS on a virtual Mac (share.c serves it to the guest).
$(B)/henge-agent: tools/henge-agent.m tools/henge-agent.entitlements
	@mkdir -p $(B)
	env -u SDKROOT -u IPHONEOS_DEPLOYMENT_TARGET xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=12.0 -fobjc-arc -Wall -Wextra -O2 -framework AppKit -framework CoreLocation $< -o $@
	codesign -f -s - $@

# Compressed in the app: tools that sign an IPA would try to sign a bare Mach-O too.
$(B)/henge-agent.gz: $(B)/henge-agent
	gzip -9 -n -c $< > $@

$(B)/share.o: host/share.c host/share.h
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/hengevm: host/main.c $(ENGINE) $(DEV) $(B)/pvg_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/audio_mac.o $(B)/vm.o $(B)/snapshot.o $(B)/dt_fixup.o $(B)/usb_host.o $(B)/mac-restore/libhengerestore.a
	$(CC) $(CFLAGS) host/main.c $(ENGINE) $(DEV) $(B)/pvg_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/audio_mac.o $(B)/vm.o $(B)/snapshot.o $(B)/dt_fixup.o $(B)/usb_host.o $(B)/mac-restore/libhengerestore.a -lz -lcompression -framework Foundation -framework CFNetwork -framework Security -framework SystemConfiguration -framework IOKit $(SLIRP_LIBS) -framework AudioToolbox -framework ParavirtualizedGraphics -framework Metal -framework IOSurface \
	    -framework Foundation -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers -framework CoreFoundation \
	    -framework AppKit -framework QuartzCore -o $@

# mmu.c: no SIMD (hv_tlb_refill runs with the guest's SIMD registers live).
$(B)/mmu.o: core/mmu.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -mgeneral-regs-only -c $< -o $@
$(B)/%.o: core/%.c core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.c host/*.h core/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.S | $(B)
	$(CC) -c $< -o $@
$(B)/%.o: devices/%.c devices/*.h core/*.h host/*.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/test_classify: tests/test_classify.c tests/classify_cases.s $(B)/classify.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_jit_region: tests/test_jit_region.c $(B)/jit_region.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_operands: tests/test_operands.c tests/operand_cases.s $(B)/operands.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_mmu: tests/test_mmu.c $(ENGINE)
	$(CC) $(CFLAGS) tests/test_mmu.c $(ENGINE) -o $@

$(B)/bench_tlbi_fanout: tests/bench_tlbi_fanout.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/bench_tlbi_range: tests/bench_tlbi_range.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/bench_sync_pressure: tests/bench_sync_pressure.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/bench_disk_scatter: tests/bench_disk_scatter.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_shutdown: tests/test_shutdown.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

# Native app lifecycle with real devices and networking; no restore assets.
$(B)/test_dns_lifecycle: tests/test_dns_lifecycle.c $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_vm_lifecycle: tests/test_vm_lifecycle.c ios/Henge/Native/henge-vm.c $(ENGINE) $(DEV) $(B)/vm.o $(B)/snapshot.o $(B)/dt_fixup.o $(B)/audio_mac.o $(B)/net_slirp.o $(B)/dns_proxy.o $(B)/share.o $(B)/usb_host.o
	$(CC) $(CFLAGS) -Iios/Henge/Native $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -lcompression -o $@

test-vm-lifecycle: $(B)/test_vm_lifecycle
	$(B)/test_vm_lifecycle
.PHONY: test-vm-lifecycle

$(B)/test_input_delivery: tests/test_input_delivery.c $(B)/virtio_input.o $(B)/xhci.o $(B)/virtio.o $(B)/pcie.o $(B)/gicv3.o $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

test-input-delivery: $(B)/test_input_delivery
	env -u HV_XHCI_LOG $<
	HV_XHCI_LOG=1 $<
.PHONY: test-input-delivery

$(B)/test_session_power: ios/Henge/SessionPowerAction.swift tests/test_session_power.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -parse-as-library $^ -o $@

test-session-power: $(B)/test_session_power
	$(B)/test_session_power
.PHONY: test-session-power

$(B)/test_sill_controls: ios/Henge/SillKeyboardModel.swift ios/Henge/SillTouchEngine.swift ios/Henge/SessionHUDPolicy.swift tests/test_sill_controls.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -parse-as-library $^ -o $@

test-sill-controls: $(B)/test_sill_controls
	$(B)/test_sill_controls
.PHONY: test-sill-controls

$(B)/test_pvg_lifecycle: tests/test_pvg_lifecycle.m devices/pvg_object_table.h $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -fobjc-arc tests/test_pvg_lifecycle.m $(ENGINE) $(DEV) $(METAL_LIBS) -o $@

$(B)/hvsparse: tools/hvsparse_main.c host/hvsparse.c host/hvsparse.h | $(B)
	$(CC) $(CFLAGS) tools/hvsparse_main.c host/hvsparse.c -o $@

# Block-level tests: test_X.c plus X_programs.S, run natively and through the JIT.
$(B)/test_devices: tests/test_devices.c tests/devices_programs.S tests/harness.S tests/harness.h $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -Itests tests/test_devices.c tests/devices_programs.S tests/harness.S $(ENGINE) $(DEV) $(METAL_LIBS) -o $@
# The device-tree identity rewrite, on crafted blobs (no machine needed).
$(B)/test_dt_fixup: tests/test_dt_fixup.c host/dt_fixup.c host/dt_fixup.h devices/platform.c devices/platform.h devices/serial.c devices/serial.h | $(B)
	$(CC) $(CFLAGS) tests/test_dt_fixup.c host/dt_fixup.c devices/platform.c devices/serial.c -o $@
$(B)/test_legacy_vmm: tests/test_legacy_vmm.c host/legacy_vmm_policy.c host/legacy_vmm.h | $(B)
	$(CC) $(CFLAGS) -Icore tests/test_legacy_vmm.c host/legacy_vmm_policy.c -o $@
$(B)/test_serial: tests/test_serial.c devices/serial.c devices/serial.h | $(B)
	$(CC) $(CFLAGS) tests/test_serial.c devices/serial.c -o $@
$(B)/test_platform: tests/test_platform.c devices/platform.c devices/platform.h devices/serial.c devices/serial.h | $(B)
	$(CC) $(CFLAGS) tests/test_platform.c devices/platform.c devices/serial.c -o $@
$(B)/test_%: tests/test_%.c tests/%_programs.S tests/harness.S tests/harness.h $(ENGINE)
	$(CC) $(CFLAGS) -Itests tests/test_$*.c tests/$*_programs.S tests/harness.S $(ENGINE) -o $@

test: all
test test-core: $(TESTS)
	@ulimit -s 65520; for t in $(TESTS); do echo "== $$t"; $$t || exit 1; done # a test keeps a whole HvCpu (2 MB of TLB and more) on its stack

$(B):
	mkdir -p $(B)

clean:
	rm -rf $(B)

.PHONY: all test test-core clean

# ---- iOS: the engine as a static library for the Henge app (ios/) ----
# make ios-lib -> build/ios/libhengevm.a. Networking links the arm64 iOS builds
# of libslirp and glib from Husk's sysroot (scripts there make them); see ios/README.md.
IOS_SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
IOS_CC = xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $(IOS_SDK)
# ios/deps/include/slirp first when it holds libslirp's headers (they are all the engine takes from there).
HUSK ?= $(if $(wildcard ../Husk/build/ios-arm64/sysroot/include/slirp/libslirp.h),../Husk,$(HOME)/Documents/Coding/Husk)
IOS_DEPS ?= $(if $(wildcard ios/deps/include/slirp/libslirp.h),ios/deps,$(HUSK)/build/ios-arm64/sysroot)
IOS_CFLAGS = -std=c11 -Wall -Wextra -O2 -mcpu=apple-m1 -g -Icore -Ihost -Idevices -I"$(IOS_DEPS)/include/slirp"
IB = build/ios
IOS_SRC = $(wildcard core/*.c) host/prof_ios.c host/jit_region.c host/disk.c host/vm.c host/legacy_vmm.c host/legacy_vmm_policy.c host/legacy_dtree.c host/snapshot.c host/dt_fixup.c host/net_slirp.c host/dns_proxy.c host/share.c host/audio_mac.c host/hvsparse.c host/usb_host.c \
          $(filter-out devices/pvg_mac.m,$(wildcard devices/*.c))
IOS_OBJ = $(patsubst %.c,$(IB)/%.o,$(IOS_SRC)) $(IB)/host/enter.o $(IB)/devices/pvg_metal.o

$(IB)/core/mmu.o: core/mmu.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -mgeneral-regs-only -c $< -o $@
$(IB)/%.o: %.c core/*.h host/*.h devices/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -c $< -o $@
$(IB)/devices/pvg_metal.o: devices/pvg_metal.m devices/*.h core/*.h host/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -Wno-unused-parameter -Wno-deprecated-declarations -c $< -o $@
$(IB)/host/enter.o: host/enter.S
	@mkdir -p $(dir $@)
	$(IOS_CC) -c $< -o $@
$(IB)/libhengevm.a: $(IOS_OBJ)
	rm -f $@
	xcrun --sdk iphoneos libtool -static -o $@ $(IOS_OBJ)
# The translation layer (tl/) for the app's experimental Mac apps: its loader and disk-image reader, not the toy AppKit.
TL_SRC = tl/loader/tl_loader.c tl/loader/tl_bundle.m tl/loader/tl_stubs.m tl/loader/tl_tlv.S tl/dmg/udif.c tl/dmg/volume.c tl/dmg/hfsplus.c tl/dmg/apfs.c tl/dmg/appinfo.c
TL_IOS_OBJ = $(patsubst %,$(IB)/%.o,$(TL_SRC))
# Henge's AppKit, for Mac apps with windows, and the table of its C symbols (made from these objects).
TL_SHIM = $(wildcard tl/shim/appkit/*.m)
TL_SHIM_IOS_OBJ = $(patsubst %,$(IB)/%.o,$(TL_SHIM))
$(IB)/tl/%.o: tl/% tl/loader/*.h tl/dmg/*.h tl/shim/appkit/*.h
	@mkdir -p $(dir $@)
	$(IOS_CC) -O2 -mcpu=apple-m1 -g -Wall -Wno-unused-parameter -fblocks $(if $(filter %.m,$<),-fobjc-arc) -c $< -o $@
$(IB)/tl/shim/hk_symbols.c: $(TL_SHIM_IOS_OBJ) tl/shim/tools/hk_symbols.sh
	@mkdir -p $(dir $@)
	tl/shim/tools/hk_symbols.sh $@ $(TL_SHIM_IOS_OBJ)
$(IB)/tl/shim/hk_symbols.o: $(IB)/tl/shim/hk_symbols.c
	$(IOS_CC) -c $< -o $@
$(IB)/libhengetl.a: $(TL_IOS_OBJ) $(TL_SHIM_IOS_OBJ) $(IB)/tl/shim/hk_symbols.o
	rm -f $@
	xcrun --sdk iphoneos libtool -static -o $@ $(TL_IOS_OBJ) $(TL_SHIM_IOS_OBJ) $(IB)/tl/shim/hk_symbols.o
ios-lib: $(IB)/libhengevm.a $(IB)/libhengetl.a
.PHONY: ios-lib

# The app's glue to it (ios/Henge/Native/henge-tl.c) on the Mac: import a disk image, describe what it holds, run a program.
$(B)/test_tl_glue: tests/test_tl_glue.c ios/Henge/Native/henge-tl.c $(TL_SRC) host/jit_region.c | $(B)
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_glue.c ios/Henge/Native/henge-tl.c $(filter-out %.m,$(TL_SRC)) host/jit_region.c \
	  -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -framework Foundation -lz -lbz2 -lcompression -o $@
# The glue for Mac apps with windows (ios/Henge/Native/henge-tl-app.m) on the Mac, against Henge's AppKit as tl/
# builds it: test_tl_app APP SNAPDIR [SECONDS] runs the app and draws its windows to PNG files.
$(B)/test_tl_app: tests/test_tl_app.m ios/Henge/Native/henge-tl-app.m ios/Henge/Native/henge-tl.c $(TL_SRC) host/jit_region.c tl/shim/appkit/*.m tl/shim/appkit/*.h | $(B)
	$(MAKE) -C tl build/tlios
	$(CC) $(CFLAGS) -fblocks -Iios/Henge/Native tests/test_tl_app.m -x objective-c -fobjc-arc ios/Henge/Native/henge-tl-app.m -x none \
	  ios/Henge/Native/henge-tl.c $(filter-out %.m,$(TL_SRC)) host/jit_region.c -x objective-c -fobjc-arc tl/loader/tl_bundle.m tl/loader/tl_stubs.m -x none \
	  tl/build/shim/*.o tl/build/shim/hk_symbols.c -framework Foundation -framework QuartzCore -framework Metal -framework CoreGraphics \
	  -framework CoreText -framework ImageIO -framework IOSurface -framework CoreVideo -framework UniformTypeIdentifiers \
	  -lz -lbz2 -lcompression -o $@
# Sample Mac programs for the app's Mac apps screen, as a disk image (read by the same import path as anyone's).
$(B)/tl-samples.dmg: tests/tl/exit3.c tl/tests/hello.c tl/tests/fnd.m tl/tests/swifty.swift tl/tests/cxx.cpp tl/tests/fw.m tl/tests/fwapp.m | $(B)
	env -u IPHONEOS_DEPLOYMENT_TARGET SDKROOT="$(shell xcrun --sdk macosx --show-sdk-path)" $(MAKE) -C tl build/hello build/fnd build/swifty build/cxx build/FW.app/Contents/MacOS/fwapp
	rm -rf $(B)/tl-samples $@ && mkdir -p $(B)/tl-samples
	cp tl/build/hello "$(B)/tl-samples/Hello (C)"
	cp tl/build/fnd "$(B)/tl-samples/Foundation sample"
	cp tl/build/swifty "$(B)/tl-samples/Swift sample"
	cp tl/build/cxx "$(B)/tl-samples/C++ sample"
	ditto tl/build/FW.app "$(B)/tl-samples/Framework sample.app"
	hdiutil create -quiet -srcfolder $(B)/tl-samples -volname "Henge Samples" -fs HFS+ -format UDZO $@
	xattr -c $@ # codesign refuses an app holding a file with Finder information

$(B)/tl-exit3: tests/tl/exit3.c | $(B)
	$(CC) -target arm64-apple-macos13 -O1 $< -o $@
test-tl-glue: $(B)/test_tl_glue $(B)/tl-exit3
	make -C tl all test-dmg >/dev/null
	$(B)/test_tl_glue
	$(B)/test_tl_glue exit3
.PHONY: test-tl-glue

# The restore stack, built from the same sources and with the same stand-ins as iOS.
$(B)/mac-restore/libhengerestore.a: tools/build_ios_restore.sh host/libusb_shim.c host/install.c host/ipsw_validate.c host/ipsw_validate.h host/curl_shim.m $(wildcard third_party/*/src/*.c) $(wildcard third_party/libirecovery/src/*.c)
	nice -n 10 tools/build_ios_restore.sh mac "$(B)/mac-restore"

# The installer: libirecovery, usbmuxd and idevicerestore (third_party, vendored
# sources) linked against host/libusb_shim.c, so they restore the virtual Mac
# through its USB port the way Virtualization.framework's installer does.
# Mac build: the libraries they need come from Homebrew (libimobiledevice,
# libtatsu, libplist, libzip).
$(RB)/libirecovery/%.o: third_party/libirecovery/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -DPACKAGE_VERSION='"1.3.1-henge"' -c $< -o $@
$(RB)/usbmuxd/%.o: third_party/usbmuxd/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -DPACKAGE_NAME='"usbmuxd"' -DPACKAGE_VERSION='"1.1.1-henge"' -Dmain=usbmuxd_main -Dlog_level=usbmuxd_log_level -c $< -o $@
$(RB)/idevicerestore/%.o: third_party/idevicerestore/%.c
	@mkdir -p $(dir $@)
	$(CC) $(RESTORE_CFLAGS) -Ithird_party/idevicerestore/src -DIDEVICERESTORE_NOMAIN -DPACKAGE_NAME='"idevicerestore"' -DPACKAGE_VERSION='"1.0.0-henge"' -c $< -o $@
$(B)/libusb_shim.o: host/libusb_shim.c host/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) -Ithird_party -c $< -o $@
$(B)/install.o: host/install.c host/*.h devices/*.h | $(B)
	$(CC) $(CFLAGS) $(RESTORE_CFLAGS) -c $< -o $@
restore-objs: $(RESTORE_OBJ)
.PHONY: restore-objs

# Session-owned display routing, independent of JIT, Metal and a connected monitor.
$(B)/test_display_targets: ios/Henge/DisplayTargetSelection.swift tests/test_display_targets.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The router's hand-off to the engine, with the engine call recorded instead of made.
$(B)/test_display_router: ios/Henge/DisplayRouter.swift ios/Henge/DisplayTargetSelection.swift tests/test_display_router.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Which external screen shows the Mac before iOS 27, for any order of session and plug events.
$(B)/test_external_screen_plan: ios/Henge/ExternalScreenPlan.swift tests/test_external_screen_plan.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The glue: fake screens and a real router, to check what each screen is told and what the engine draws.
$(B)/test_legacy_external_display: ios/Henge/LegacyExternalDisplay.swift ios/Henge/ExternalScreenPlan.swift ios/Henge/MacPresentation.swift ios/Henge/DisplayRouter.swift ios/Henge/DisplayTargetSelection.swift tests/test_legacy_external_display.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Info.plist must declare the external display scene role with ExternalDisplaySceneDelegate, or iOS 17-26 never offer the display.
$(B)/test_scene_manifest: tests/test_scene_manifest.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

$(B)/test_pvg_page_runs: tests/test_pvg_page_runs.c devices/pvg_page_runs.h | $(B)
	$(CC) $(CFLAGS) $< -o $@

test-display-routing: $(B)/test_display_targets $(B)/test_display_router $(B)/test_external_screen_plan $(B)/test_legacy_external_display $(B)/test_scene_manifest $(B)/test_pvg_page_runs
	$(B)/test_display_targets
	$(B)/test_display_router
	$(B)/test_external_screen_plan
	$(B)/test_legacy_external_display
	$(B)/test_scene_manifest ios/Henge/Info.plist ios/Henge/ExternalDisplaySceneDelegate.swift
	$(B)/test_pvg_page_runs
.PHONY: test-display-routing

# What the JIT setup tells the user and when it retries by itself, for each kind of network path and helper error.
$(B)/test_jit_advice: ios/Henge/JIT/JITNetworkAdvice.swift tests/test_jit_advice.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-jit-advice: $(B)/test_jit_advice
	$(B)/test_jit_advice
.PHONY: test-jit-advice

# The host identity table and the icon-snapping for the guest's About This Mac.
$(B)/test_device_identity: ios/Henge/DeviceIdentity.swift tests/test_device_identity.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-identity: $(B)/test_device_identity
	$(B)/test_device_identity
.PHONY: test-identity

# RAM advice must not change a full or over-physical-RAM configuration.
$(B)/test_guest_ram_budget: ios/Henge/AppLanguage.swift ios/Henge/GuestRAMBudget.swift tests/test_guest_ram_budget.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-memory-config: $(B)/test_guest_ram_budget
	$(B)/test_guest_ram_budget
.PHONY: test-memory-config

# Sign-out and team changes must invalidate previous asynchronous work.
$(B)/test_more_ram: ios/Henge/MoreRam/MoreRamOperationState.swift tests/test_more_ram.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-more-ram: $(B)/test_more_ram
	$(B)/test_more_ram
.PHONY: test-more-ram

# Cache validation and file ownership use the production Swift helpers.
$(B)/test_restore_image_validation: ios/Henge/MachineStorageSafety.swift ios/Henge/RestoreImageValidation.swift tests/test_restore_image_validation.swift host/ipsw_validate.h | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -import-objc-header host/ipsw_validate.h $(filter %.swift,$^) -o $@

$(B)/test_ranged_download: ios/Henge/MachineStorageSafety.swift ios/Henge/RangedDownload.swift tests/test_ranged_download.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-install-safety: $(B)/test_restore_image_validation $(B)/test_ranged_download
	$(B)/test_restore_image_validation
	$(B)/test_ranged_download
.PHONY: test-install-safety

# The native validator links the same vendored parsers as the shipped installer.
$(B)/test_ipsw_validation: host/ipsw_validate.c host/ipsw_validate.h tests/test_ipsw_validation.c $(B)/mac-restore/libhengerestore.a | $(B)
	$(CC) $(CFLAGS) -Ithird_party/libzip/lib -I$(B)/mac-restore/deps/libzip -Ithird_party/libplist/include \
		host/ipsw_validate.c tests/test_ipsw_validation.c $(B)/mac-restore/libhengerestore.a -lz -o $@

test-ipsw-validation: $(B)/test_ipsw_validation
	$(B)/test_ipsw_validation
.PHONY: test-ipsw-validation

$(B)/test_machine_storage_safety: ios/Henge/MachineStorageSafety.swift tests/test_machine_storage_safety.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -parse-as-library $^ -o $@

$(B)/test_virtual_mac_memory: ios/Henge/AppLanguage.swift ios/Henge/GuestRAMBudget.swift ios/Henge/VirtualMac.swift ios/Henge/PortableMachineManifest.swift ios/Henge/GuestMemory.swift tests/test_virtual_mac_memory.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -parse-as-library $^ -o $@

$(B)/test_external_storage_target: ios/Henge/AppLanguage.swift ios/Henge/GuestRAMBudget.swift ios/Henge/PortableMachineManifest.swift ios/Henge/MachineStorageSafety.swift ios/Henge/ExternalInstallStorage.swift tests/test_external_storage_target.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -parse-as-library $^ -o $@

test-storage-safety: $(B)/test_machine_storage_safety $(B)/test_virtual_mac_memory $(B)/test_external_storage_target
	$(B)/test_machine_storage_safety
	$(B)/test_virtual_mac_memory
	$(B)/test_external_storage_target
.PHONY: test-storage-safety

$(B)/test_app_language: ios/Henge/AppLanguage.swift tests/test_app_language.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

$(B)/Localizations.bundle/.compiled: ios/Henge/Resources/Localizable.xcstrings | $(B)
	mkdir -p "$(B)/Localizations.bundle"
	xcrun xcstringstool compile --output-directory "$(B)/Localizations.bundle" $<
	touch $@

test-localization: $(B)/test_app_language $(B)/Localizations.bundle/.compiled
	$(B)/test_app_language "$(abspath $(B)/Localizations.bundle)"
.PHONY: test-localization

$(B)/test_engine_tuning: ios/Henge/EngineTuning.swift tests/test_engine_tuning.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-engine-tuning: $(B)/test_engine_tuning
	$(B)/test_engine_tuning
.PHONY: test-engine-tuning

$(B)/test_native_log_tail: ios/Henge/NativeLogTail.swift tests/test_native_log_tail.swift | $(B)
	xcrun --sdk macosx swiftc -O -swift-version 5 -warnings-as-errors $^ -o $@

test-native-log: $(B)/test_native_log_tail
	$<
.PHONY: test-native-log

$(B)/test_physical_mouse_buttons: ios/Henge/PhysicalMouseButtons.swift tests/test_physical_mouse_buttons.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-physical-mouse: $(B)/test_physical_mouse_buttons
	$<
.PHONY: test-physical-mouse

$(B)/test_boot_frame_capture: ios/Henge/BootFrameCapture.swift tests/test_boot_frame_capture.swift ios/Henge/Native/henge-vm.h | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors -import-objc-header ios/Henge/Native/henge-vm.h $(filter %.swift,$^) -o $@

test-boot-frame: $(B)/test_boot_frame_capture
	$<
.PHONY: test-boot-frame

$(B)/test_app_language_ui: ios/Henge/AppLanguage.swift ios/Henge/AppLanguageScope.swift tests/test_app_language_ui.swift | $(B)
	xcrun --sdk macosx swiftc -swift-version 5 -warnings-as-errors $^ -o $@

test-localization-ui: $(B)/test_app_language_ui $(B)/Localizations.bundle/.compiled
	$(B)/test_app_language_ui "$(abspath $(B)/Localizations.bundle)"
.PHONY: test-localization-ui

$(B)/test_bench: tests/jit_loop_fixture.h

$(B)/test_jit_metadata: tests/test_jit_metadata.c tests/bench_programs.S tests/harness.S tests/harness.h tests/jit_loop_fixture.h $(ENGINE) | $(B)
	$(CC) $(CFLAGS) -Itests tests/test_jit_metadata.c tests/bench_programs.S tests/harness.S $(ENGINE) -o $@

test-jit-metadata: $(B)/test_jit_metadata
	$(B)/test_jit_metadata
.PHONY: test-jit-metadata

test-ios-jit-availability:
	python3 -B tests/test_ios_jit_availability.py
.PHONY: test-ios-jit-availability
