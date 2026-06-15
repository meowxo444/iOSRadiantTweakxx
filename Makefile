export ARCHS = arm64
export TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = rootless

INSTALL_TARGET_PROCESSES = TIDAL

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YouLyPlusTidal

# ---------------------------------------------------------------------------
# Swift bridge
# ---------------------------------------------------------------------------
# YLPSubtitleBridge.swift is compiled OUTSIDE Theos's Swift pipeline. The reason:
# cross-compiling Swift to iOS from a non-Apple (Linux) host cannot build the
# Foundation/UIKit/Dispatch Clang modules that Theos's pipeline would pull in.
# The bridge is intentionally stdlib-only (String/Array/UnsafeRawPointer), which
# compiles cleanly. It is linked as a plain object file; the ObjC side reaches it
# through the @_cdecl C entry points declared in YLPBridge.h (no -Swift.h needed).
SWIFTC ?= /home/user/swift-5.8.1/swift-5.8.1-RELEASE-ubuntu22.04/usr/bin/swiftc
SWIFT_DEPLOY ?= 15.0
SWIFT_BRIDGE_OBJ = $(CURDIR)/.swift_obj/YLPSubtitleBridge.o

YouLyPlusTidal_FILES = Tweak.xm Tweak+Karaoke.xm \
                       YLPModel.m YLPModel+Words.m \
                       YLPFetcher.m YLPController.m \
                       YLPPlaybackClock.m YLPKaraokeLineView.m YLPKaraokeDriver.m \
                       YLPRefresh.m YLPModeButton.m

YouLyPlusTidal_OBJ_FILES = $(SWIFT_BRIDGE_OBJ)

YouLyPlusTidal_CFLAGS  = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
YouLyPlusTidal_FRAMEWORKS = UIKit Foundation CoreFoundation MediaPlayer AVFoundation QuartzCore CoreText
YouLyPlusTidal_LIBRARIES  = objc
# Swift runtime lives in the SDK's usr/lib/swift (libswiftCore.tbd etc.)
YouLyPlusTidal_LDFLAGS = -L$(SYSROOT)/usr/lib/swift -lswiftCore -Wl,-rpath,/usr/lib/swift

include $(THEOS_MAKE_PATH)/tweak.mk

# ---------------------------------------------------------------------------
# Rule: compile the stdlib-only Swift bridge with the Linux swift toolchain.
# Runs once for the single arch (arm64); output is linked as an object file.
# $(SYSROOT) is the iPhoneOS16.5.sdk root (set by the Theos target makefiles).
# ---------------------------------------------------------------------------
.PHONY: swift-bridge
swift-bridge: $(SWIFT_BRIDGE_OBJ)

$(SWIFT_BRIDGE_OBJ): YLPSubtitleBridge.swift
	@mkdir -p $(dir $@)
	@echo " ==> Compiling Swift bridge (stdlib-only) for arm64..."
	@$(SWIFTC) -target arm64-apple-ios$(SWIFT_DEPLOY) -sdk "$(SYSROOT)" -resource-dir "$(SYSROOT)/usr/lib/swift" -swift-version 5 -emit-object -O -parse-as-library -runtime-compatibility-version none $< -o $@

# Make sure the bridge is compiled before the instance is linked.
before-$(TWEAK_NAME)-all:: swift-bridge

# Ensure `make clean` also removes the out-of-band Swift object.
before-$(TWEAK_NAME)-clean::
	@rm -rf $(CURDIR)/.swift_obj
