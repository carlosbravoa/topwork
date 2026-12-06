APP_NAME := MultipassDesktopPoC
APP      := build/$(APP_NAME).app
BIN      := $(APP)/Contents/MacOS/$(APP_NAME)
CONFIG   ?= release
INSTANCE ?= default

.PHONY: build run ip ssh clean

VIRGL := vendor/virglrenderer/lib/libvirglrenderer.a

# Patched virglrenderer for the prototype GPU device. Built once.
$(VIRGL): scripts/build-virglrenderer.sh $(wildcard patches/virglrenderer-*.patch)
	rm -rf vendor/build/virglrenderer-*
	scripts/build-virglrenderer.sh

build: $(VIRGL)
	swift build -c $(CONFIG)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp .build/$(CONFIG)/$(APP_NAME) $(BIN)
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	cp -R guest $(APP)/Contents/Resources/guest
	codesign --force --sign - --entitlements Resources/entitlements.plist $(APP)

# Runs the binary inside the bundle directly, so logs go to this terminal.
run: build
	$(BIN) $(INSTANCE)

ip:
	@scripts/guest-ip.sh $(INSTANCE)

ssh:
	@INSTANCE=$(INSTANCE) scripts/guest-ssh.sh

clean:
	rm -rf .build build
