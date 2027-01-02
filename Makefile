SDK := $(shell xcrun --sdk iphoneos --show-sdk-path)
CC := $(shell xcrun --sdk iphoneos --find clang++)

TARGET := build/Live3D.dylib
SRCS := \
	src/L3DPathAndHooks.mm \
	src/L3DDepthEngine.mm \
	src/L3DEngine.mm \
	src/L3DMetalHook.mm \
	src/L3DVideoHook.mm \
	src/L3DPtCoreHook.mm \
	src/L3DConnectSync.mm \
	src/L3DCalibrationVC.mm \
	src/L3DShenAICalibrationVC.mm \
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
	-framework CoreML \
	-framework CoreMedia \
	-framework CoreVideo \
	-framework VideoToolbox \
	-framework OpenGLES

PROTO_TARGET := build/Live3DPrototype
PROTO_SRCS := \
	prototype/ProtoS3DCore.mm \
	prototype/ProtoV3DMTKView.mm \
	prototype/ProtoSettingsVC.mm \
	prototype/ProtoCalibrationVC.mm \
	prototype/ProtoPlayerVC.mm \
	prototype/AppDelegate.mm \
	prototype/main.mm

PROTO_LDFLAGS := \
	-Wl,-rpath,@executable_path/Frameworks \
	-framework Foundation \
	-framework UIKit \
	-framework QuartzCore \
	-framework Metal \
	-framework MetalKit \
	-framework AVFoundation \
	-framework CoreGraphics \
	-framework CoreImage \
	-framework CoreML \
	-framework CoreMedia \
	-framework CoreVideo \
	-framework PhotosUI \
	-framework UniformTypeIdentifiers

all: $(TARGET) $(PROTO_TARGET)

$(TARGET): $(SRCS)
	@mkdir -p build
	$(CC) $(CFLAGS) $(LDFLAGS) $(SRCS) -o $(TARGET)
	codesign --force --sign - $(TARGET)
	@echo "=== Built $(TARGET) ==="
	file $(TARGET)
	otool -L $(TARGET)

$(PROTO_TARGET): $(PROTO_SRCS)
	@mkdir -p build
	$(CC) $(CFLAGS) -Iprototype $(PROTO_LDFLAGS) $(PROTO_SRCS) -o $(PROTO_TARGET)
	codesign --force --sign - $(PROTO_TARGET)
	@echo "=== Built $(PROTO_TARGET) ==="
	file $(PROTO_TARGET)
	otool -L $(PROTO_TARGET)

clean:
	rm -rf build
