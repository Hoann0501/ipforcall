THEOS_PACKAGE_SCHEME = rootless
ARCHS = arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = IPForCallBacklight

IPForCallBacklight_FILES = Tweak.xm
IPForCallBacklight_CFLAGS = -fobjc-arc
IPForCallBacklight_FRAMEWORKS = Foundation CoreFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
