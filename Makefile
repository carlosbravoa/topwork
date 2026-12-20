APP_NAME := Topwork
APP      := build/$(APP_NAME).app
BIN      := $(APP)/Contents/MacOS/$(APP_NAME)
# Each running virtual machine is a process of this helper app, nested in the main app.
HELPER   := $(APP)/Contents/Helpers/TopworkVM.app
CONFIG   ?= release
INSTANCE ?= default
EPOXY    := /opt/homebrew/opt/libepoxy/lib/libepoxy.0.dylib
MOLTENVK := /opt/homebrew/opt/molten-vk/lib/libMoltenVK.dylib
# Signed with a "Developer ID Application" certificate when the keychain has one, with the
# hardened runtime and a timestamp, which notarization asks for. Otherwise ad hoc, which is
# enough to run the app on the Mac that built it. `make SIGN_ID=-` forces ad hoc.
SIGN_ID  ?= $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application[^"]*\)".*/\1/p' | head -1)
ifeq ($(strip $(SIGN_ID)),)
SIGN_ID  := -
endif
ifeq ($(SIGN_ID),-)
SIGN     := codesign --force --sign - --timestamp=none
else
# A timestamp from Apple's server only for what is given out: the server does not always
# answer, and a build left half signed is killed when it starts.
TIMESTAMP = --timestamp=none
dist notarize: TIMESTAMP = --timestamp
SIGN      = codesign --force --sign "$(SIGN_ID)" --options runtime $(TIMESTAMP)
endif
# The commit the app is built from, shown in its About panel next to the version.
BUILD_ID := $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)$(shell git diff --quiet HEAD 2>/dev/null || echo +)

# The provisioning profile that grants the helper the USB entitlement (not in the repository).
PROFILE  ?= $(HOME)/Library/Application Support/Topwork/Topwork_VM_Developer_ID.provisionprofile

.PHONY: build open run test dist notarize ip ssh clean

VIRGL := vendor/virglrenderer/lib/libvirglrenderer.a

# Patched virglrenderer for GPU acceleration. Built once.
$(VIRGL): scripts/build-virglrenderer.sh $(wildcard patches/virglrenderer-*.patch)
	rm -rf vendor/build/virglrenderer-* vendor/build/venus-main vendor/venus
	scripts/build-virglrenderer.sh

# The result is self-contained: it runs on a Mac with no developer tools and no Homebrew.
build: $(VIRGL)
	swift build -c $(CONFIG)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources $(APP)/Contents/Frameworks
	mkdir -p $(HELPER)/Contents/MacOS
	cp .build/$(CONFIG)/$(APP_NAME) $(BIN)
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(BUILD_ID)" $(APP)/Contents/Info.plist
	cp Resources/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns 2>/dev/null || true
	cp -R guest $(APP)/Contents/Resources/guest
	# The licences of the app and of what it carries travel with it.
	cp LICENSE THIRD-PARTY-NOTICES.md $(APP)/Contents/Resources/
	cp -R licenses $(APP)/Contents/Resources/licenses
	# libepoxy and MoltenVK do not come with macOS. They travel in the bundle.
	cp $(EPOXY) $(APP)/Contents/Frameworks/libepoxy.0.dylib
	chmod u+w $(APP)/Contents/Frameworks/libepoxy.0.dylib
	install_name_tool -id @rpath/libepoxy.0.dylib $(APP)/Contents/Frameworks/libepoxy.0.dylib
	install_name_tool -change $(EPOXY) @rpath/libepoxy.0.dylib \
		-add_rpath @executable_path/../Frameworks \
		-add_rpath @executable_path/../../../../Frameworks $(BIN)
	# The helper is the same program under its own bundle identity.
	cp $(BIN) $(HELPER)/Contents/MacOS/$(APP_NAME)
	cp Resources/VM-Info.plist $(HELPER)/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(BUILD_ID)" $(HELPER)/Contents/Info.plist
	mkdir -p $(HELPER)/Contents/Resources
	cp Resources/AppIcon.icns $(HELPER)/Contents/Resources/AppIcon.icns 2>/dev/null || true
	# The program that goes into each launcher app made for a Linux program.
	cp .build/$(CONFIG)/TopworkLauncher $(APP)/Contents/Helpers/TopworkLauncher
	# Set Up Programs, for virtual machines created before program support was part of the
	# base image. Laid out as in the source: the script finds guest/programs beside scripts.
	mkdir -p $(APP)/Contents/Resources/scripts
	cp scripts/programs-setup.sh scripts/guest-ssh.sh scripts/guest-ip.sh $(APP)/Contents/Resources/scripts/
	# Vulkan for the guest: virglrenderer loads MoltenVK by name from here.
	cp $(MOLTENVK) $(APP)/Contents/Frameworks/libMoltenVK.dylib
	chmod u+w $(APP)/Contents/Frameworks/libMoltenVK.dylib
	install_name_tool -id @rpath/libMoltenVK.dylib $(APP)/Contents/Frameworks/libMoltenVK.dylib
	$(SIGN) $(APP)/Contents/Frameworks/libMoltenVK.dylib
	$(SIGN) $(APP)/Contents/Frameworks/libepoxy.0.dylib
	$(SIGN) $(APP)/Contents/Helpers/TopworkLauncher
	# USB pass-through needs a provisioning profile for the helper's identifier. With one
	# (and a Developer ID), the helper carries it and the USB entitlement; without, it is
	# built as before and has no USB menu.
	@if [ -f "$(PROFILE)" ] && [ "$(SIGN_ID)" != "-" ]; then \
		cp "$(PROFILE)" $(HELPER)/Contents/embedded.provisionprofile; \
		echo "USB pass-through: profile embedded"; \
		$(SIGN) --entitlements Resources/entitlements-usb.plist $(HELPER); \
	else \
		$(SIGN) --entitlements Resources/entitlements.plist $(HELPER); \
	fi
	$(SIGN) --entitlements Resources/entitlements.plist $(APP)
	scripts/check-minimum-macos.sh $(APP)

# Opens the manager window.
open: build
	open $(APP)

# Runs one instance directly, so its logs go to this terminal.
run: build
	$(BIN) $(INSTANCE)

# Regression test without a person at the screen, on both Ubuntu releases. Each run
# creates a virtual machine, checks it and moves it to the Trash. See scripts/test.sh.
test: build
	scripts/test.sh resolute
	scripts/test.sh noble

# A disk image to hand to someone else: open it and drag the app to Applications.
dist: build
	rm -rf build/dist build/$(APP_NAME).dmg
	mkdir -p build/dist
	cp -R $(APP) "build/dist/Topwork.app"
	ln -s /Applications build/dist/Applications
	hdiutil create -quiet -volname "Topwork" -srcfolder build/dist \
		-ov -format UDZO build/$(APP_NAME).dmg
	rm -rf build/dist
ifneq ($(SIGN_ID),-)
	codesign --force --sign "$(SIGN_ID)" --timestamp build/$(APP_NAME).dmg
endif
	@echo "Created build/$(APP_NAME).dmg"

# Sends the disk image to Apple, waits for the answer and attaches the ticket to the image,
# so that macOS opens a downloaded copy without the "Open Anyway" step. Needs a Developer ID
# signature and credentials stored once with:
#   xcrun notarytool store-credentials topwork --apple-id <Apple ID> --team-id <team>
NOTARY_PROFILE ?= topwork
notarize: dist
	xcrun notarytool submit build/$(APP_NAME).dmg --keychain-profile $(NOTARY_PROFILE) --wait
	xcrun stapler staple build/$(APP_NAME).dmg
	spctl -a -t open --context context:primary-signature -v build/$(APP_NAME).dmg

ip:
	@scripts/guest-ip.sh $(INSTANCE)

ssh:
	@INSTANCE=$(INSTANCE) scripts/guest-ssh.sh

clean:
	rm -rf .build build
