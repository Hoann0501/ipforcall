THEOS_PACKAGE_SCHEME = rootless
ARCHS = arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = TGKeepCamTweak

TGKeepCamTweak_FILES = Tweak.xm
TGKeepCamTweak_CFLAGS = -fobjc-arc
TGKeepCamTweak_FRAMEWORKS = Foundation CoreFoundation UIKit AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
