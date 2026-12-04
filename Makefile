ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
PACKAGE_VERSION = 1.0.9
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KeyboardDark
KeyboardDark_FILES = Tweak.m
KeyboardDark_CFLAGS = -fobjc-arc
KeyboardDark_FRAMEWORKS = Foundation UIKit CoreGraphics

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
