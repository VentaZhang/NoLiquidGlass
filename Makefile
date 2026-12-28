ARCHS = arm64
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NoLiquidGlassDark

NoLiquidGlassDark_FILES = Tweak.xm
NoLiquidGlassDark_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
NoLiquidGlassDark_FRAMEWORKS = Foundation CoreFoundation UIKit WebKit

include $(THEOS_MAKE_PATH)/tweak.mk
