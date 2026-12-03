.POSIX:
SHELL := /bin/bash

APP_NAME := GroqDictate
SCHEME := $(APP_NAME)
PROJECT := $(APP_NAME).xcodeproj
BUNDLE_ID := com.groqdictate

BUILD_ROOT := .build
DERIVED_DATA := $(BUILD_ROOT)/DerivedData
DIST_DIR := dist

HOST_ARCH := $(shell uname -m)
DEV_DESTINATION := platform=macOS,arch=$(HOST_ARCH)
RELEASE_DESTINATION := generic/platform=macOS
VALIDATE_DESTINATION := platform=macOS
LOCAL_TEST_DESTINATION := $(DEV_DESTINATION)
IOS_SCHEME := GroqDictateIOS
IOS_DERIVED_DATA := $(BUILD_ROOT)/iOSDerivedData
IOS_BUILD_DESTINATION := generic/platform=iOS Simulator

DEBUG_APP := $(DERIVED_DATA)/Build/Products/Debug/$(APP_NAME).app
DEBUG_EXECUTABLE := $(DEBUG_APP)/Contents/MacOS/$(APP_NAME)
RELEASE_APP := $(DERIVED_DATA)/Build/Products/Release/$(APP_NAME).app
RELEASE_APP_UNSIGNED := $(RELEASE_APP)
GIT_COMMIT := $(shell git describe --always --dirty 2>/dev/null || echo "")
VALIDATE_RESULT_DIR := $(BUILD_ROOT)/ValidateResults
VALIDATE_RESULT_BUNDLE := $(VALIDATE_RESULT_DIR)/$(APP_NAME).xcresult
LOCAL_TEST_RESULT_DIR := $(BUILD_ROOT)/LocalTestResults
LOCAL_TEST_RESULT_BUNDLE := $(LOCAL_TEST_RESULT_DIR)/$(APP_NAME).xcresult

APP_PATH ?= /Applications/$(APP_NAME).app
INSTALLED_EXECUTABLE := $(APP_PATH)/Contents/MacOS/$(APP_NAME)

SIGNED_APP := $(DIST_DIR)/$(APP_NAME).app
ZIP_PATH := $(DIST_DIR)/$(APP_NAME).zip
ENTITLEMENTS_FILE := GroqDictate/GroqDictate.entitlements

DEVELOPER_ID_APP ?=
NOTARY_PROFILE ?=
DEVELOPMENT_TEAM ?= G729H95F8U
KEYCHAIN_SERVICE ?= $(BUNDLE_ID)
KEYCHAIN_ACCOUNT ?= groq-api-key
VALIDATE_SIGNING_FLAGS := CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=

# Optional behavior flags
RESET ?= 0
INSTALL ?= 0
DEBUG_PERSIST ?= 0
TEST_ONLY ?=

.PHONY: help doctor clean reset generate verify-generated-project core-test validate dev install run test ios-build release

help:
	@echo "GroqDictate pipeline (simplified)"
	@echo ""
	@echo "Core commands:"
	@echo "  make generate               Regenerate $(PROJECT) from project.yml"
	@echo "  make verify-generated-project  Ensure committed $(PROJECT) matches project.yml"
	@echo "  make core-test              Run GroqDictateCore SwiftPM tests"
	@echo "  make test                   Run GroqDictateCore tests and signed local Debug tests"
	@echo "  make validate               Run unsigned automation validation"
	@echo "  make dev                    Build Debug, verify team $(DEVELOPMENT_TEAM), install to /Applications, run"
	@echo "  make install                Build signed Release (team $(DEVELOPMENT_TEAM)), verify TCC team, install to /Applications, run"
	@echo "  make ios-build              Build the unsigned iPhone simulator app"
	@echo "  make run                    Alias for make dev"
	@echo "  make release                Build Release, sign, notarize, verify"
	@echo "  make reset FORCE=1          Remove local app/system traces for clean testing"
	@echo "  make doctor                 Verify required local tooling"
	@echo "  make clean                  Remove build/dist artifacts"
	@echo ""
	@echo "Flags:"
	@echo "  RESET=1                     Run reset first (supported by make dev)"
	@echo "  INSTALL=1                   Install notarized release app to APP_PATH"
	@echo "  DEBUG_PERSIST=1             Enable persistent debug logs via app defaults"
	@echo "  TEST_ONLY=Suite/testName    Filter make test to a specific test"
	@echo ""
	@echo "Release variables:"
	@echo "  DEVELOPER_ID_APP='Developer ID Application: Name (TEAMID)'"
	@echo "  NOTARY_PROFILE='notarytool-keychain-profile'"
	@echo ""
	@echo "Examples:"
	@echo "  make test"
	@echo "  make test TEST_ONLY=GroqDictateTests/HotkeyMonitorTests"
	@echo "  make dev RESET=1 FORCE=1 DEBUG_PERSIST=1"
	@echo "  make release DEVELOPER_ID_APP='Developer ID Application: Name (TEAMID)' NOTARY_PROFILE='profile' INSTALL=1 DEBUG_PERSIST=1"

doctor:
	@set -euo pipefail; \
	xcodebuild -version; \
	xcodegen --version; \
	xcrun --find notarytool >/dev/null; \
	xcrun --find stapler >/dev/null; \
	codesign --version; \
	spctl --version || true

generate:
	@xcodegen generate

verify-generated-project:
	@set -euo pipefail; \
	tmp_dir="$$(mktemp -d)"; \
	cp -R "$(PROJECT)" "$$tmp_dir/$(PROJECT)"; \
	trap 'rm -rf "$$tmp_dir"' EXIT; \
	$(MAKE) --no-print-directory generate; \
	diff -qr \
		-x xcshareddata \
		"$$tmp_dir/$(PROJECT)" "$(PROJECT)" >/dev/null || { \
		echo "❌ $(PROJECT) is out of date with project.yml"; \
		echo "Run 'xcodegen generate' and commit the generated project changes."; \
		git --no-pager diff --no-index -- \
			":(exclude)$$tmp_dir/$(PROJECT)/xcshareddata" \
			":(exclude)$(PROJECT)/xcshareddata" \
			"$$tmp_dir/$(PROJECT)" "$(PROJECT)" || true; \
		exit 1; \
	}; \
	echo "✅ Generated project matches project.yml"

core-test:
	@set -euo pipefail; \
	swift test --package-path Packages/GroqDictateCore; \
	echo "✅ GroqDictateCore tests complete"

validate:
	@set -euo pipefail; \
	$(MAKE) --no-print-directory verify-generated-project; \
	$(MAKE) --no-print-directory core-test; \
	rm -rf "$(VALIDATE_RESULT_DIR)"; \
	mkdir -p "$(VALIDATE_RESULT_DIR)"; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Debug \
		-destination "$(VALIDATE_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(VALIDATE_RESULT_BUNDLE)" \
		$(VALIDATE_SIGNING_FLAGS) \
		test; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Release \
		-destination "$(RELEASE_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		$(VALIDATE_SIGNING_FLAGS) \
		build; \
	test -d "$(VALIDATE_RESULT_BUNDLE)" || { echo "❌ Missing xcresult bundle at $(VALIDATE_RESULT_BUNDLE)"; exit 1; }; \
	echo "✅ Validation complete"

ios-build:
	@set -euo pipefail; \
	$(MAKE) --no-print-directory verify-generated-project; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(IOS_SCHEME)" \
		-configuration Debug \
		-destination "$(IOS_BUILD_DESTINATION)" \
		-derivedDataPath "$(IOS_DERIVED_DATA)" \
		CODE_SIGNING_ALLOWED=NO \
		build; \
	echo "✅ iPhone simulator build complete"

test:
	@set -euo pipefail; \
	$(MAKE) --no-print-directory verify-generated-project; \
	if [ -z "$(TEST_ONLY)" ]; then \
		$(MAKE) --no-print-directory core-test; \
	fi; \
	rm -rf "$(LOCAL_TEST_RESULT_DIR)"; \
	mkdir -p "$(LOCAL_TEST_RESULT_DIR)"; \
	test_filter_args=""; \
	if [ -n "$(TEST_ONLY)" ]; then \
		test_filter_args="-only-testing:$(TEST_ONLY)"; \
	fi; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Debug \
		-destination "$(LOCAL_TEST_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		-resultBundlePath "$(LOCAL_TEST_RESULT_BUNDLE)" \
		DEVELOPMENT_TEAM="$(DEVELOPMENT_TEAM)" \
		$$test_filter_args \
		test; \
	test -d "$(LOCAL_TEST_RESULT_BUNDLE)" || { echo "❌ Missing xcresult bundle at $(LOCAL_TEST_RESULT_BUNDLE)"; exit 1; }; \
	echo "✅ Signed local tests complete"

clean:
	@rm -rf "$(BUILD_ROOT)" "$(DIST_DIR)"

reset:
	@set -euo pipefail; \
	test "$(FORCE)" = "1" || { echo "❌ Destructive action. Re-run with FORCE=1"; exit 1; }; \
	pkill -x "$(APP_NAME)" >/dev/null 2>&1 || true; \
	rm -rf "$(APP_PATH)"; \
	rm -rf "$(BUILD_ROOT)" "$(DIST_DIR)"; \
	defaults delete "$(BUNDLE_ID)" >/dev/null 2>&1 || true; \
	rm -f "$${HOME}/Library/Preferences/$(BUNDLE_ID).plist"; \
	rm -rf "$${HOME}/Library/Caches/$(BUNDLE_ID)"; \
	rm -rf "$${HOME}/Library/HTTPStorages/$(BUNDLE_ID)"; \
	rm -f "$${HOME}/Library/HTTPStorages/$(BUNDLE_ID).binarycookies"; \
	rm -rf "$${HOME}/Library/Saved Application State/$(BUNDLE_ID).savedState"; \
	rm -rf "$${HOME}/Library/Logs/$(APP_NAME)"; \
	rm -rf "$${HOME}/Library/Application Support/$(APP_NAME)"; \
	rm -rf "$${HOME}/Library/Application Support/$(BUNDLE_ID)"; \
	security delete-generic-password -s "$(KEYCHAIN_SERVICE)" -a "$(KEYCHAIN_ACCOUNT)" >/dev/null 2>&1 || true; \
	rm -f "$${TMPDIR:-/tmp}/groqdictate"*.wav "$${TMPDIR:-/tmp}/groqdictate"*.flac; \
	rm -f "$${TMPDIR:-/tmp}/groqdictate-upload-"*.multipart; \
	rm -rf "$${TMPDIR:-/tmp}/groqdictate-recordings"; \
	tccutil reset Microphone "$(BUNDLE_ID)" >/dev/null 2>&1 || true; \
	tccutil reset Accessibility "$(BUNDLE_ID)" >/dev/null 2>&1 || true; \
	tccutil reset ListenEvent "$(BUNDLE_ID)" >/dev/null 2>&1 || true; \
	tccutil reset PostEvent "$(BUNDLE_ID)" >/dev/null 2>&1 || true; \
	echo "✅ Local app state reset complete for $(BUNDLE_ID)"; \
	echo "ℹ️  macOS-managed login/background entries may remain; remove them in System Settings → General → Login Items"

dev:
	@set -euo pipefail; \
	if [ "$(RESET)" = "1" ]; then \
		$(MAKE) --no-print-directory reset FORCE=$(FORCE); \
	fi; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Debug \
		-destination "$(DEV_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		DEVELOPMENT_TEAM="$(DEVELOPMENT_TEAM)" \
		GIT_COMMIT="$(GIT_COMMIT)" \
		-quiet; \
	test -d "$(DEBUG_APP)" || { echo "❌ Debug build output missing"; exit 1; }; \
	actual_team="$$(codesign -dvvv "$(DEBUG_APP)" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n1)"; \
	test "$$actual_team" = "$(DEVELOPMENT_TEAM)" || { echo "❌ Expected TeamIdentifier=$(DEVELOPMENT_TEAM), got '$$actual_team' (refusing to install and break TCC)"; exit 1; }; \
	mkdir -p "$$(dirname "$(APP_PATH)")"; \
	pkill -x "$(APP_NAME)" >/dev/null 2>&1 || true; \
	if [ -d "$(APP_PATH)" ]; then \
		rsync -a --delete "$(DEBUG_APP)/" "$(APP_PATH)/"; \
	else \
		cp -R "$(DEBUG_APP)" "$(APP_PATH)"; \
	fi; \
	test -x "$(INSTALLED_EXECUTABLE)" || { echo "❌ Executable not found: $(INSTALLED_EXECUTABLE)"; exit 1; }; \
	codesign --verify --deep --strict "$(APP_PATH)"; \
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$(APP_PATH)"; \
	if [ "$(DEBUG_PERSIST)" = "1" ]; then \
		defaults write "$(BUNDLE_ID)" debug-logging-enabled -bool true; \
		echo "✅ Persistent debug logging enabled"; \
	fi; \
	echo "✅ Debug app installed (team $(DEVELOPMENT_TEAM), commit $(GIT_COMMIT)): $(APP_PATH)"; \
	open -a "$(APP_PATH)"

install:
	@set -euo pipefail; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Release \
		-destination "$(DEV_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		DEVELOPMENT_TEAM="$(DEVELOPMENT_TEAM)" \
		GIT_COMMIT="$(GIT_COMMIT)" \
		-quiet; \
	test -d "$(RELEASE_APP)" || { echo "❌ Release build output missing"; exit 1; }; \
	actual_team="$$(codesign -dvvv "$(RELEASE_APP)" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n1)"; \
	test "$$actual_team" = "$(DEVELOPMENT_TEAM)" || { echo "❌ Expected TeamIdentifier=$(DEVELOPMENT_TEAM), got '$$actual_team' (refusing to install and break TCC)"; exit 1; }; \
	mkdir -p "$$(dirname "$(APP_PATH)")"; \
	pkill -x "$(APP_NAME)" >/dev/null 2>&1 || true; \
	if [ -d "$(APP_PATH)" ]; then \
		rsync -a --delete "$(RELEASE_APP)/" "$(APP_PATH)/"; \
	else \
		cp -R "$(RELEASE_APP)" "$(APP_PATH)"; \
	fi; \
	test -x "$(INSTALLED_EXECUTABLE)" || { echo "❌ Executable not found: $(INSTALLED_EXECUTABLE)"; exit 1; }; \
	codesign --verify --deep --strict "$(APP_PATH)"; \
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$(APP_PATH)"; \
	echo "✅ Signed Release app installed (team $(DEVELOPMENT_TEAM), commit $(GIT_COMMIT)): $(APP_PATH)"; \
	open -a "$(APP_PATH)"

run: dev

release:
	@set -euo pipefail; \
	test -n "$(DEVELOPER_ID_APP)" || { echo "❌ DEVELOPER_ID_APP is required"; exit 1; }; \
	test -n "$(NOTARY_PROFILE)" || { echo "❌ NOTARY_PROFILE is required"; exit 1; }; \
	xcodebuild \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration Release \
		-destination "$(RELEASE_DESTINATION)" \
		-derivedDataPath "$(DERIVED_DATA)" \
		CODE_SIGNING_ALLOWED=NO \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGN_IDENTITY="" \
		-quiet; \
	test -d "$(RELEASE_APP_UNSIGNED)" || { echo "❌ Release build output missing"; exit 1; }; \
	rm -rf "$(DIST_DIR)"; \
	mkdir -p "$(DIST_DIR)"; \
	cp -R "$(RELEASE_APP_UNSIGNED)" "$(SIGNED_APP)"; \
	codesign \
		--force \
		--options runtime \
		--timestamp \
		--entitlements "$(ENTITLEMENTS_FILE)" \
		--sign "$(DEVELOPER_ID_APP)" \
		"$(SIGNED_APP)"; \
	codesign --verify --deep --strict --verbose=2 "$(SIGNED_APP)"; \
	rm -f "$(ZIP_PATH)"; \
	ditto -c -k --keepParent "$(SIGNED_APP)" "$(ZIP_PATH)"; \
	xcrun notarytool submit "$(ZIP_PATH)" --keychain-profile "$(NOTARY_PROFILE)" --wait; \
	xcrun stapler staple -v "$(SIGNED_APP)"; \
	xcrun stapler validate -v "$(SIGNED_APP)"; \
	spctl -a -vvv --type execute "$(SIGNED_APP)"; \
	rm -f "$(ZIP_PATH)"; \
	ditto -c -k --keepParent "$(SIGNED_APP)" "$(ZIP_PATH)"; \
	if [ "$(DEBUG_PERSIST)" = "1" ]; then \
		defaults write "$(BUNDLE_ID)" debug-logging-enabled -bool true; \
		echo "✅ Persistent debug logging enabled"; \
	fi; \
	echo "✅ Release artifacts ready: $(SIGNED_APP), $(ZIP_PATH)"; \
	if [ "$(INSTALL)" = "1" ]; then \
		mkdir -p "$$(dirname "$(APP_PATH)")"; \
		pkill -x "$(APP_NAME)" >/dev/null 2>&1 || true; \
		rm -rf "$(APP_PATH)"; \
		cp -R "$(SIGNED_APP)" "$(APP_PATH)"; \
		echo "✅ Installed release app: $(APP_PATH)"; \
	fi
