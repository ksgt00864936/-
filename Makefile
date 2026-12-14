TARGET := iphone:clang:latest:15.0
ARCHS := arm64
INSTALL_TARGET_PROCESSES := Aweme

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = SyCanClone
SyCanClone_FILES := $(wildcard Sources/*.m)
SyCanClone_CFLAGS := -fobjc-arc -ISources -Wno-deprecated-declarations -Wno-unused-function
SyCanClone_FRAMEWORKS := Foundation UIKit AVFoundation CoreMedia CoreVideo VideoToolbox \
                         AudioToolbox CoreImage QuartzCore Security CoreGraphics
SyCanClone_LIBRARIES :=
include $(THEOS_MAKE_PATH)/library.mk
