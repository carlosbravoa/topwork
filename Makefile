APP_NAME := MultipassDesktopPoC
APP      := build/$(APP_NAME).app
BIN      := $(APP)/Contents/MacOS/$(APP_NAME)
CONFIG   ?= release
INSTANCE ?= default

.PHONY: build run ip ssh clean

build:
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
	@ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
		ubuntu@$$(scripts/guest-ip.sh $(INSTANCE))

clean:
	rm -rf .build build
