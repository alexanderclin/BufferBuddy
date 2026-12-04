ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = YouTube

TWEAK_NAME = BufferBuddy
BufferBuddy_FILES = Tweak.x BBSettings.m BBPolicyEngine.c
BufferBuddy_CFLAGS = -fobjc-arc
BufferBuddy_FRAMEWORKS = CoreMedia

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
