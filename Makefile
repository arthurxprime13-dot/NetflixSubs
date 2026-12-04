ARCHS = arm64
TARGET := iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

# A plain dylib to inject into a sideloaded Netflix IPA. It uses the Objective-C
# runtime directly and links neither Substrate nor anything outside the IPA:
# libass and its dependencies are built by ci/build-libass.sh and linked statically.
LIBRARY_NAME = NXSubs

LIBASS_PREFIX ?= $(CURDIR)/libass-ios

NXSubs_FILES = Tweak.m NXSubtitles.m NXHUD.m NXLog.m NXMenu.m NXSync.m NXNativeRow.m NXQualityLog.m NXHook.m NXTimingProbe.m NXZoom.m NXPiP.m
NXSubs_FRAMEWORKS = Foundation UIKit QuartzCore AVFoundation AVKit MediaPlayer UniformTypeIdentifiers CoreText CoreGraphics CoreMedia CoreFoundation
NXSubs_CFLAGS = -fobjc-arc -Wno-error -I$(LIBASS_PREFIX)/include
NXSubs_LDFLAGS = -Wl,-install_name,@rpath/NXSubs.dylib -L$(LIBASS_PREFIX)/lib \
	-lass -lharfbuzz -lfribidi -lfreetype -lc++ -lz -liconv

include $(THEOS_MAKE_PATH)/library.mk
