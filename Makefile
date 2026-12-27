ARCHS = arm64
TARGET := iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless
FINALPACKAGE = 1

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NoLiquidGlass

NoLiquidGlass_FILES = Tweak.xm
NoLiquidGlass_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
NoLiquidGlass_FRAMEWORKS = Foundation CoreFoundation

include $(THEOS_MAKE_PATH)/tweak.mk
