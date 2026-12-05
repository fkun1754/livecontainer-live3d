SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := $(shell xcrun --sdk iphoneos --find clang++)

TARGET := build/Live3D.dylib
SRCS := \
	src/L3DPathAndHooks.mm \
	src/L3DEngine.mm \
	src/L3DMetalHook.mm \
	src/L3DVideoHook.mm \
	src/L3DConnectSync.mm \
	src/L3DCalibrationVC.mm \
	src/L3DFloatingUI.mm \
	src/Live3DEntry.mm

CFLAGS := \
	-arch arm64 \
	-isysroot $(SDK) \
	-miphoneos-version-min=15.6 \
	-fobjc-arc \
	-std=c++17 \
	-O2 \
	-Wall \
	-Wno-deprecated-declarations \
	-Isrc

LDFLAGS := \
	-dynamiclib \
	-install_name @rpath/Live3D.dylib \
	-framework Foundation \
	-framework UIKit \
	-framework QuartzCore \
	-framework Metal \
	-framework MetalKit \
	-framework AVFoundation \
	-framework CoreGraphics \
	-framework CoreImage \
	-framework CoreMedia \
	-framework CoreVideo \
	-framework OpenGLES

all: $(TARGET)

$(TARGET): $(SRCS)
	@mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) $(SRCS) -o $(TARGET)
	codesign --force --sign - $(TARGET)
	@echo "=== Built $(TARGET) ==="
	file $(TARGET)
	otool -L $(TARGET)

clean:
	rm -rf build
