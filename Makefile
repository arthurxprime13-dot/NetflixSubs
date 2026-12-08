ARCHS = arm64
TARGET := iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

# A plain dylib to inject into a sideloaded IPA; links nothing outside iOS.
LIBRARY_NAME = NXExpiry

NXExpiry_FILES = Tweak.m
NXExpiry_FRAMEWORKS = Foundation UIKit UserNotifications
NXExpiry_CFLAGS = -fobjc-arc
NXExpiry_LDFLAGS = -Wl,-install_name,@rpath/NXExpiry.dylib

include $(THEOS_MAKE_PATH)/library.mk
