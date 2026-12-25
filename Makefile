# Apelin Xcode build and jailbreak Debian packaging (roothide, rootless)

SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c

ROOT_DIR            := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
PROJECT             := $(ROOT_DIR)/Apelin.xcodeproj
SCHEME              := Apelin
CONFIGURATION       ?= Release
DERIVED_DATA        ?= /private/tmp/apelin-deriveddata
ifneq ($(filter /tmp /tmp/%,$(DERIVED_DATA)),)
$(error DERIVED_DATA='$(DERIVED_DATA)' starts with /tmp (symlink to /private/tmp); pass /private/tmp/... so SwiftPM checkout paths stay canonical and package manifests do not lose headers)
endif

DEVICE_DESTINATION  := generic/platform=iOS
PRODUCTS_DIR        := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)-iphoneos
TARGET_INTERMEDIATES := $(DERIVED_DATA)/Build/Intermediates.noindex/Apelin.build/$(CONFIGURATION)-iphoneos
APP_BUNDLE          := $(PRODUCTS_DIR)/Apelin.app
DAEMON_BINARY       := $(PRODUCTS_DIR)/apelind
WORKERS             := apelin-environment apelin-build apelin-agent apelin-diagnostics apelin-log-reader
WORKER_ENTITLEMENTS := $(addprefix $(ROOT_DIR)/Packaging/Workers/,$(addsuffix .entitlements,$(WORKERS)))
PACKAGE_ID          := wiki.qaq.apelin
BUNDLE_ID           := wiki.qaq.apelin
DAEMON_ID           := wiki.qaq.apelind
PROJECT_OBJECT_VERSION := 77

FLAVOR              ?= roothide
ifeq ($(FLAVOR),roothide)
PACKAGE_PREFIX      :=
PACKAGE_ARCHITECTURE := iphoneos-arm64e
else ifeq ($(FLAVOR),rootless)
PACKAGE_PREFIX      := /var/jb
PACKAGE_ARCHITECTURE := iphoneos-arm64
else
$(error FLAVOR must be roothide or rootless, got '$(FLAVOR)')
endif

CONFIG_DIR          := $(ROOT_DIR)/Configuration
VERSION_CONFIG      := $(CONFIG_DIR)/Version.xcconfig
xcconfig_setting     = $(strip $(shell awk -F= '$$1 ~ /^[[:space:]]*$(1)[[:space:]]*$$/ { gsub(/[[:space:]]/, "", $$2); print $$2; exit }' "$(VERSION_CONFIG)"))
APP_VERSION         := $(call xcconfig_setting,MARKETING_VERSION)
BUILD_NUMBER        ?= $(shell git -C "$(ROOT_DIR)" rev-list --count HEAD 2>/dev/null || echo 1)
DEB_OUTPUT          ?= $(ROOT_DIR)/build/Packages/$(PACKAGE_ID)_$(APP_VERSION)_$(PACKAGE_ARCHITECTURE).deb

XPC_SHIM_DIR        := $(ROOT_DIR)/Shared/XPCShim
XCODEBUILD_WRAPPER  := $(ROOT_DIR)/Scripts/run-xcodebuild.sh
DEB_PACKAGER        := $(ROOT_DIR)/Scripts/package-deb.sh
VERSION_APPLIER     := $(ROOT_DIR)/Scripts/apply-version.sh
LICENSE_COLLECTOR   := $(ROOT_DIR)/Scripts/collect-licenses.py
STRINGS_CHECK       := $(ROOT_DIR)/Scripts/check-strings.py
SOURCES_CHECK       := $(ROOT_DIR)/Scripts/check-sources.py
PLISTS_CHECK        := $(ROOT_DIR)/Scripts/check-plists.py
RPATH_CHECK         := $(ROOT_DIR)/Scripts/check-rpath-dependencies.py
SYSTEM_ONLY_CHECK   := $(ROOT_DIR)/Scripts/check-system-only.py
HOST_TESTS          := $(ROOT_DIR)/Scripts/run-host-tests.sh
DEVICE_TOOL         := $(ROOT_DIR)/Scripts/device.py
CONTROL_TEMPLATE    := $(ROOT_DIR)/Packaging/DEBIAN/control
ENTITLEMENTS        := $(ROOT_DIR)/Packaging/Apelin.entitlements
DAEMON_ENTITLEMENTS := $(ROOT_DIR)/Packaging/Apelind.entitlements
WIDGET_ENTITLEMENTS := $(ROOT_DIR)/Packaging/ApelinWidgets.entitlements
TEMPLATE_ENTITLEMENTS := $(wildcard $(ROOT_DIR)/Extensions/Development/wiki.qaq.apelin.dev.app/templates/*/Packaging/*.entitlements) \
	$(wildcard $(ROOT_DIR)/Extensions/Development/wiki.qaq.apelin.dev.cli/templates/*/Packaging/*.entitlements)
AGENT_TOOL_ENTITLEMENTS := $(wildcard $(ROOT_DIR)/Extensions/AgentTools/*/Packaging/*/entitlements.plist)
APP_GROUP           := group.wiki.qaq.apelin
LAUNCH_DAEMON       := $(ROOT_DIR)/Packaging/$(DAEMON_ID).plist
SOURCE_ROOTS        := $(ROOT_DIR)/Apelin $(ROOT_DIR)/Apelind $(ROOT_DIR)/Shared $(ROOT_DIR)/Widgets $(ROOT_DIR)/Workers $(ROOT_DIR)/Packages/ApelinKit/Sources

APELINKIT           := $(ROOT_DIR)/Packages/ApelinKit
SWIFTPM_SCRATCH     ?= $(APELINKIT)/.build
TOOLHOST            := $(ROOT_DIR)/Packages/ApelinToolHost
RUNESTONE           := $(ROOT_DIR)/Packages/Runestone
TOOLHOST_SCRATCH    ?= $(call package_scratch,ApelinToolHost)
IRISIN_SHIM_DIR     := $(ROOT_DIR)/Apelind/Vendor/IrisinExternalClient/CIrisinExternalXPC
HARNESS_PACKAGES    := $(filter-out ApelinKit Runestone,$(notdir $(patsubst %/Package.swift,%,$(wildcard $(ROOT_DIR)/Packages/*/Package.swift))))
ifeq ($(origin SWIFTPM_SCRATCH),file)
package_scratch      = $(ROOT_DIR)/Packages/$(1)/.build
else
package_scratch      = $(SWIFTPM_SCRATCH)-$(1)
endif

PACKAGES_DIR        := $(ROOT_DIR)/build/Packages
SCHEMA_FIXTURES_CHECK := $(ROOT_DIR)/Documents/Schemas/Tools/check-fixtures.py
TEMPLATES_CHECK     := $(ROOT_DIR)/Extensions/Development/check-templates.py
EXTENSIONS_PACKAGER := $(ROOT_DIR)/Extensions/Development/package-extensions.sh
AGENT_TOOLS_BUILDER := $(ROOT_DIR)/Extensions/AgentTools/Disassembler/Scripts/build-agent-tools.sh
AGENT_TOOLS_SCRATCH ?= $(DERIVED_DATA)/AgentToolsSPM
DEV_EXTENSIONS      := wiki.qaq.apelin.dev.app wiki.qaq.apelin.dev.tweak wiki.qaq.apelin.dev.cli wiki.qaq.apelin.dev.preferences
DEV_RECOMMENDS      := wiki.qaq.apelin.dev.app, wiki.qaq.apelin.dev.tweak, wiki.qaq.apelin.dev.cli, wiki.qaq.apelin.dev.preferences
DIAGNOSTICS_SCRATCH := $(call package_scratch,ApelinDiagnostics)
AGENT_SCRATCH       := $(call package_scratch,ApelinAgent)
IOS_DEPLOYMENT_FLOOR := $(shell sed -n 's/^[[:space:]]*IPHONEOS_DEPLOYMENT_TARGET[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' "$(CONFIG_DIR)/Base.xcconfig")
IOS_SDK_TIER        := 27.1

DEVICE_HOST         ?= 127.0.0.1
DEVICE_PORT         ?= 2333
DEVICE_USER         ?= mobile
DEVICE_PASSWORD     ?= alpine
VPHONE              ?=
VPHONE_HOST         ?=
DEVICE_TOOL_ENV      = VPHONE=$(call shell_word,$(VPHONE)) VPHONE_HOST=$(call shell_word,$(VPHONE_HOST)) \
	DEVICE_USER=$(call shell_word,$(DEVICE_USER)) DEVICE_PASSWORD=$(call shell_word,$(DEVICE_PASSWORD)) \
	$(if $(filter-out file,$(origin DEVICE_HOST)),DEVICE_HOST=$(call shell_word,$(DEVICE_HOST)) DEVICE_PORT=$(call shell_word,$(DEVICE_PORT)))
DIRECT_DEVICE_ENV    = VPHONE= VPHONE_HOST= DEVICE_HOST=$(call shell_word,$(DEVICE_HOST)) DEVICE_PORT=$(call shell_word,$(DEVICE_PORT)) \
	DEVICE_USER=$(call shell_word,$(DEVICE_USER)) DEVICE_PASSWORD=$(call shell_word,$(DEVICE_PASSWORD))
SUITE               ?= smoke

XCODEBUILD := $(XCODEBUILD_WRAPPER) \
	-project "$(PROJECT)" -scheme "$(SCHEME)" -derivedDataPath "$(DERIVED_DATA)" \
	-skipMacroValidation -skipPackagePluginValidation \
	CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
	CURRENT_PROJECT_VERSION="$(BUILD_NUMBER)" \
	OTHER_CFLAGS='$$(inherited) -ffile-prefix-map=$(DERIVED_DATA)=DerivedData -ffile-prefix-map=$(ROOT_DIR)=.'

ifeq ($(APP_VERSION),)
$(error MARKETING_VERSION is missing from Configuration/Version.xcconfig)
endif

shell_word = '$(subst ','\'',$(1))'

.PHONY: sdk-tier all help print-version print-build-number print-deb-path set-version check format harness build _package deb deb-roothide deb-rootless deb-all deb-extensions deb-agent-tools template-archive install vphone install-app vphone-app device-status device-install device-test device-run old-runtime clean

all: deb

help:
	@echo "Apelin:"
	@echo "  harness         Mac host tests (AppHarness, ExecutableWatch, ChatTranscript, SessionHost, Packages/*, macOS typechecks)"
	@echo "  check           Validate project, plists, strings, sources and packaging inputs"
	@echo "  build           Build unsigned Apelin.app and apelind for iPhoneOS (iOS $(IOS_SDK_TIER)+ SDK)"
	@echo "  deb             Build, ad-hoc sign and package .deb (FLAVOR=$(FLAVOR)); also deb-roothide, deb-rootless, deb-all"
	@echo "  deb-extensions  Package the four development extensions (roothide & rootless)"
	@echo "  deb-agent-tools Package agent tool extensions and GPL assembler source archive"
	@echo "  install         Package for FLAVOR and update DEVICE_HOST:DEVICE_PORT (vphone for running VM)"
	@echo "  install-app     Incremental Apelin.app overlay onto DEVICE_HOST:DEVICE_PORT (vphone-app for running VM)"
	@echo "  device-status   Inspect installed packages/services on device or vphone"
	@echo "  device-install  Install all built packages without building"
	@echo "  device-test     Run console suite (SUITE=$(SUITE); Scripts/device.py list)"
	@echo "  device-run      Run console scripts by name (SCRIPT='i1-smoke terminal')"
	@echo "  set-version     Write VERSION=x.y.z [BUILD=n] into Configuration/Version.xcconfig"
	@echo "  clean           Remove derived data and generated packages"

print-version:
	@echo "$(APP_VERSION)"

print-build-number:
	@echo "$(BUILD_NUMBER)"

print-deb-path:
	@echo "$(DEB_OUTPUT)"

set-version:
	@test -n "$(VERSION)" || { echo "usage: make set-version VERSION=1.2.3 [BUILD=42]" >&2; exit 64; }
	@"$(VERSION_APPLIER)" "$(VERSION)" $(BUILD)

sdk-tier:
	@sdk="$$(xcrun --sdk iphoneos --show-sdk-version 2>/dev/null || true)"; \
	if [[ -z "$$sdk" || "$$(printf '%s\n%s\n' "$(IOS_SDK_TIER)" "$$sdk" | sort -V | head -n1)" != "$(IOS_SDK_TIER)" ]]; then \
		echo "error: iPhoneOS SDK is $${sdk:-missing}; Apelin requires iOS $(IOS_SDK_TIER)+ (select Xcode with xcode-select or DEVELOPER_DIR)" >&2; \
		exit 69; \
	fi; \
	echo "ok: iPhoneOS SDK $$sdk"

format:
	@command -v swiftformat >/dev/null || { echo "error: swiftformat is required (install it with your preferred package manager)" >&2; exit 69; }
	swiftformat "$(ROOT_DIR)"

check:
	@for tool in xcodebuild ldid dpkg-deb; do \
		command -v "$$tool" >/dev/null || { echo "error: $$tool is required (install it with your preferred package manager)" >&2; exit 69; }; \
	done
	@test -d "$(PROJECT)" || { echo "error: Apelin.xcodeproj is missing" >&2; exit 66; }
	@for script in "$(DEB_PACKAGER)" "$(VERSION_APPLIER)" "$(XCODEBUILD_WRAPPER)" "$(LICENSE_COLLECTOR)" \
		"$(STRINGS_CHECK)" "$(SOURCES_CHECK)" "$(PLISTS_CHECK)" "$(RPATH_CHECK)" "$(SYSTEM_ONLY_CHECK)" \
		"$(HOST_TESTS)" "$(SCHEMA_FIXTURES_CHECK)" "$(TEMPLATES_CHECK)" \
		"$(EXTENSIONS_PACKAGER)" "$(AGENT_TOOLS_BUILDER)" "$(DEVICE_TOOL)" "$(ROOT_DIR)/Scripts/check-run-xcodebuild.sh"; do \
		test -x "$$script" || { echo "error: $${script#$(ROOT_DIR)/} is not executable" >&2; exit 66; }; \
	done
	@"$(ROOT_DIR)/Scripts/check-run-xcodebuild.sh"
	@for xcconfig in Version Base Development Release; do \
		test -f "$(CONFIG_DIR)/$$xcconfig.xcconfig" || { echo "error: Configuration/$$xcconfig.xcconfig is missing" >&2; exit 66; }; \
	done
	@[[ "$(APP_VERSION)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$$ ]] || { echo "error: MARKETING_VERSION must look like 1.2.3, got '$(APP_VERSION)'" >&2; exit 65; }
	@[[ "$(BUILD_NUMBER)" =~ ^[0-9]+$$ ]] || { echo "error: build number must be an integer, got '$(BUILD_NUMBER)'" >&2; exit 65; }
	@[[ -n "$(IOS_DEPLOYMENT_FLOOR)" ]] || { echo "error: IPHONEOS_DEPLOYMENT_TARGET is missing from Configuration/Base.xcconfig" >&2; exit 65; }
	@objver="$$(sed -n 's/^[[:space:]]*objectVersion = \([0-9]*\);.*/\1/p' "$(PROJECT)/project.pbxproj")"; \
		[[ "$$objver" == "$(PROJECT_OBJECT_VERSION)" ]] || { echo "error: project.pbxproj objectVersion must stay $(PROJECT_OBJECT_VERSION), got '$$objver'" >&2; exit 65; }
	@! grep -nE '^[[:space:]]*(MARKETING_VERSION|CURRENT_PROJECT_VERSION|IPHONEOS_DEPLOYMENT_TARGET) =' "$(PROJECT)/project.pbxproj" \
		|| { echo "error: versions and deployment target live in Configuration/*.xcconfig, not project.pbxproj" >&2; exit 65; }
	@grep -qF 'collect-licenses.py' "$(PROJECT)/project.pbxproj" \
		|| { echo "error: Collect Licenses build phase is missing from Apelin target" >&2; exit 65; }
	@test -f "$(ROOT_DIR)/Licenses/review.json" || { echo "error: Licenses/review.json is missing" >&2; exit 66; }
	@for grammar in "$(RUNESTONE)"/Sources/TreeSitter*/; do \
		test -f "$$grammar/LICENSE" || { echo "error: $${grammar#$(ROOT_DIR)/} has no LICENSE beside it" >&2; exit 65; }; \
	done
	@for license in "$(RUNESTONE)/LICENSE" "$(RUNESTONE)"/Sources/*/LICENSE; do \
		found=; for notice in "$(ROOT_DIR)"/Licenses/*/LICENSE; do cmp -s "$$license" "$$notice" && { found=1; break; }; done; \
		[[ -n "$$found" ]] || { echo "error: $${license#$(ROOT_DIR)/} has no copy in Licenses/<name>/LICENSE" >&2; exit 65; }; \
	done
	@test -f "$(CONTROL_TEMPLATE)" || { echo "error: Debian control template is missing" >&2; exit 66; }
	@for script in postinst prerm postrm; do \
		sh -n "$(ROOT_DIR)/Packaging/DEBIAN/$$script" || { echo "error: Packaging/DEBIAN/$$script does not parse" >&2; exit 65; }; \
		[[ "$$(grep -c '$(DAEMON_ID)' "$(ROOT_DIR)/Packaging/DEBIAN/$$script")" == 1 ]] \
			|| { echo "error: Packaging/DEBIAN/$$script must name $(DAEMON_ID) exactly once, alone on its line" >&2; exit 65; }; \
	done
	@! grep -nE '[A-Za-z0-9_@]2>' "$(ROOT_DIR)"/Packaging/DEBIAN/* \
		|| { echo "error: redirect glued to preceding word in Packaging/DEBIAN/*" >&2; exit 65; }
	@python3 "$(ROOT_DIR)/Scripts/test-daemon-registration.py"
	@! grep -nw 'uicache' "$(ROOT_DIR)"/Packaging/DEBIAN/* \
		|| { echo "error: maintainer hook calls uicache (uikittools triggers register the app)" >&2; exit 65; }
	@grep -qE '^Depends:.*firmware \(>= $(IOS_DEPLOYMENT_FLOOR)\).*uikittools.*com\.icli\.icli \(' "$(CONTROL_TEMPLATE)" \
		|| { echo "error: control must depend on firmware (>= $(IOS_DEPLOYMENT_FLOOR)), uikittools and a version of com.icli.icli" >&2; exit 65; }
	@! grep -nE '^[^#]*launchctl' "$(ROOT_DIR)"/Packaging/DEBIAN/* \
		|| { echo "error: maintainer hook calls launchctl (the package depends on icli instead)" >&2; exit 65; }
	@[[ "$$(sed -n 's/^Recommends: //p' "$(CONTROL_TEMPLATE)")" == "$(DEV_RECOMMENDS)" ]] \
		|| { echo "error: control must recommend exactly: $(DEV_RECOMMENDS)" >&2; exit 65; }
	@! grep -nE '^(Pre-Depends|Depends):.*wiki\.qaq\.apelin\.|^(Recommends|Suggests):.*agent-tools' "$(CONTROL_TEMPLATE)" \
		|| { echo "error: IDE must not depend on an extension or recommend an agent tool" >&2; exit 65; }
	@for extension in $(DEV_EXTENSIONS); do \
		test -f "$(ROOT_DIR)/Extensions/Development/$$extension/manifest.json" \
			|| { echo "error: control recommends $$extension, which Extensions/Development lacks" >&2; exit 66; }; \
	done
	@for control in "$(CONTROL_TEMPLATE)" "$(ROOT_DIR)"/Extensions/*/*/Packaging/*/control "$(ROOT_DIR)"/Extensions/Development/Packaging/*/control; do \
		icon="$$(sed -n 's#^Icon: https://owngoal-dev.github.io/Apelin/##p' "$$control")"; \
		[[ -n "$$icon" && -f "$(ROOT_DIR)/Documents/Site/$$icon" ]] \
			|| { echo "error: $${control#$(ROOT_DIR)/} has no Icon file in Documents/Site" >&2; exit 65; }; \
	done
	@icon="$$(sed -n 's#.*"https://owngoal-dev.github.io/Apelin/\(icons/[^"]*\)".*#\1#p' "$(ROOT_DIR)/Packages/ApelinKit/Sources/ApelinEnvironment/Toolchain/ToolchainPackaging.swift")"; \
		[[ -n "$$icon" && -f "$(ROOT_DIR)/Documents/Site/$$icon" ]] \
			|| { echo "error: toolchain deb Icon is not a file in Documents/Site" >&2; exit 65; }
	@python3 -I -B "$(SCHEMA_FIXTURES_CHECK)" >/dev/null
	@python3 -I -B "$(TEMPLATES_CHECK)" --no-build >/dev/null
	@python3 -I -B "$(DEVICE_TOOL)" lint
	@plutil -lint "$(ENTITLEMENTS)" "$(DAEMON_ENTITLEMENTS)" "$(WIDGET_ENTITLEMENTS)" "$(LAUNCH_DAEMON)" $(WORKER_ENTITLEMENTS)
	@for entitlements in $(WORKER_ENTITLEMENTS); do \
		! /usr/libexec/PlistBuddy -c 'Print :wiki.qaq.apelin.client' "$$entitlements" >/dev/null 2>&1 \
			|| { echo "error: $${entitlements#$(ROOT_DIR)/} carries client entitlement" >&2; exit 65; }; \
	done
	@"$(PLISTS_CHECK)" gpu "$(ENTITLEMENTS)" $(TEMPLATE_ENTITLEMENTS)
	@"$(PLISTS_CHECK)" entitlements "$(ENTITLEMENTS)" "$(DAEMON_ENTITLEMENTS)" "$(WIDGET_ENTITLEMENTS)" $(WORKER_ENTITLEMENTS) $(TEMPLATE_ENTITLEMENTS) $(AGENT_TOOL_ENTITLEMENTS)
	@"$(SYSTEM_ONLY_CHECK)" --project-only "$(PROJECT)"
	@"$(PLISTS_CHECK)" launchd "$(LAUNCH_DAEMON)" --substituted-by "$(DEB_PACKAGER)"
	@for key in RunAtLoad KeepAlive AbandonProcessGroup; do \
		! /usr/libexec/PlistBuddy -c "Print :$$key" "$(LAUNCH_DAEMON)" >/dev/null 2>&1 \
			|| { echo "error: apelind is on demand; launchd plist must not set $$key" >&2; exit 65; }; \
	done
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :MachServices:wiki.qaq.apelin.service' "$(LAUNCH_DAEMON)")" == true ]] \
		|| { echo "error: launchd plist must advertise wiki.qaq.apelin.service" >&2; exit 65; }
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :SoftResourceLimits:NumberOfFiles' "$(LAUNCH_DAEMON)")" == "10240" ]] \
		|| { echo "error: launchd plist requires 10240 soft file-descriptor limit" >&2; exit 65; }
	@[[ "$$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$(LAUNCH_DAEMON)")" == "@PREFIX@/usr/libexec/apelind" ]] \
		|| { echo "error: launchd plist must start @PREFIX@/usr/libexec/apelind" >&2; exit 65; }
	@for entitlements in "$(ENTITLEMENTS)" "$(WIDGET_ENTITLEMENTS)"; do \
		[[ "$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups' "$$entitlements" 2>/dev/null | sed -n 's/^ *\(group\.[^ ]*\)$$/\1/p')" == "$(APP_GROUP)" ]] \
			|| { echo "error: $${entitlements#$(ROOT_DIR)/} must carry exactly App Group $(APP_GROUP)" >&2; exit 65; }; \
	done
	@grep -qF 'appGroup = "$(APP_GROUP)"' "$(ROOT_DIR)/Widgets/Shared/ChatWidgetSnapshot.swift" \
		|| { echo "error: ChatWidgetStore.appGroup must be $(APP_GROUP)" >&2; exit 65; }
	@for key in wiki.qaq.apelin.client com.apple.private.security.no-sandbox platform-application com.apple.security.exception.mach-lookup.global-name; do \
		! /usr/libexec/PlistBuddy -c "Print :$$key" "$(WIDGET_ENTITLEMENTS)" >/dev/null 2>&1 \
			|| { echo "error: ApelinWidgets.entitlements must stay sandboxed (found $$key)" >&2; exit 65; }; \
	done
	@test -f "$(XPC_SHIM_DIR)/module.modulemap" -a -f "$(XPC_SHIM_DIR)/shim.h" \
		|| { echo "error: Shared/XPCShim is missing" >&2; exit 66; }
	@grep -qF 'SWIFT_INCLUDE_PATHS' "$(CONFIG_DIR)/Base.xcconfig" \
		|| { echo "error: Configuration/Base.xcconfig must add Shared/XPCShim to SWIFT_INCLUDE_PATHS" >&2; exit 65; }
	@hits="$$(grep -rnE '\bXPC_(TYPE|ERROR|ARRAY_APPEND)[A-Z_0-9]*' --include='*.swift' $(SOURCE_ROOTS) "$(ROOT_DIR)/Tests" || true)"; \
		[[ -z "$$hits" ]] || { echo "error: SDK XPC macro named in Swift (use AppXPC):" >&2; echo "$$hits" >&2; exit 65; }
	@hits="$$(grep -rnE 'NSLocalizedString|String\(localized: *"[A-Z0-9_]+"' --include='*.swift' $(SOURCE_ROOTS) || true)"; \
		[[ -z "$$hits" ]] || { echo "error: use English String.LocalizationValue, never NSLocalizedString or SHOUTING_KEY:" >&2; echo "$$hits" >&2; exit 65; }
	@hits="$$(grep -rnE 'UIImage\(named: *"AppIcon"' --include='*.swift' $(SOURCE_ROOTS) || true)"; \
		[[ -z "$$hits" ]] || { echo "error: never look up AppIcon by name (draw AppIconMark):" >&2; echo "$$hits" >&2; exit 65; }
	@hits="$$(grep -rnwE 'exit|_exit' --include='*.swift' "$(ROOT_DIR)/Apelin" | grep -vE '^[^:]+/QuietExit\.swift:|^[^:]+:[0-9]+:[[:space:]]*//' | grep -E '\b_?exit\(' || true)"; \
		[[ -z "$$hits" ]] || { echo "error: app exits through QuietExit.run only:" >&2; echo "$$hits" >&2; exit 65; }
	@test ! -e "$(ROOT_DIR)/CLAUDE.md" || { echo "error: AGENTS.md is the only notes file; remove CLAUDE.md" >&2; exit 65; }
	@"$(STRINGS_CHECK)" check "$(ROOT_DIR)/Apelin" "$(ROOT_DIR)/Widgets"
	@"$(SOURCES_CHECK)" --root "$(ROOT_DIR)" --ios-floor "$(IOS_DEPLOYMENT_FLOOR)" --app-root "$(ROOT_DIR)/Apelin" $(SOURCE_ROOTS)

harness:
	@python3 -I -B "$(ROOT_DIR)/Tests/ToolchainAudit/test_inventory.py"
	@python3 -I -B "$(ROOT_DIR)/Tests/Scripts/test_lints.py"
	@"$(HOST_TESTS)" executable-watch
	@swift test --package-path "$(APELINKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" && echo "ok: ApelinKit tests"
	@$(foreach package,$(HARNESS_PACKAGES),swift test --package-path "$(ROOT_DIR)/Packages/$(package)" --scratch-path "$(call package_scratch,$(package))" && echo "ok: $(package) tests" && ) true
	@"$(SYSTEM_ONLY_CHECK)" "$(APELINKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" \
		--toolhost-scratch-path "$(TOOLHOST_SCRATCH)" --diagnostics-scratch-path "$(DIAGNOSTICS_SCRATCH)"
	@swift build --package-path "$(TOOLHOST)" --scratch-path "$(TOOLHOST_SCRATCH)" --target ApelinToolHost
	@find_mod() { \
		local scratch="$$1" mod="$$2" c; \
		for c in "$$scratch/out/Products/Debug" "$$scratch/debug/Modules" "$$scratch/debug"; do \
			[[ -e "$$c/$$mod.swiftmodule" ]] && { echo "$$c"; return 0; }; \
		done; \
		echo "error: no $$mod.swiftmodule under $$scratch" >&2; return 1; \
	}; \
	module_flags() { \
		local scratch="$$1" m; m="$$(find_mod "$$scratch" ApelinProtocol)" || return 1; echo "-I $$m"; \
		{ find "$$scratch/out" -name '*.modulemap' -path '*GeneratedModuleMaps*' 2>/dev/null; \
		  find "$$scratch" -path '*/debug/*.build/module.modulemap' -not -path '*/out/*' -not -path '*/index-build/*' 2>/dev/null; \
		  find "$$scratch/checkouts" -name module.modulemap -not -path '*/Tests/*' 2>/dev/null; } \
			| sed 's/^/-Xcc -fmodule-map-file=/'; \
		find "$$scratch/artifacts" -type d -name '*.framework' -path '*/macos-*' -prune 2>/dev/null \
			| xargs -n1 dirname | sort -u | sed 's/^/-F /'; \
	}; \
	toolhost_modules="$$(find_mod "$(TOOLHOST_SCRATCH)" ApelinToolHost)"; \
	modules="$$(find_mod "$(SWIFTPM_SCRATCH)" ApelinProtocol)"; \
	kit_flags="$$(module_flags "$(SWIFTPM_SCRATCH)")"; \
	"$(HOST_TESTS)" app-harness "$$modules" && \
	"$(HOST_TESTS)" chat-transcript "$$modules" && \
	xcrun --sdk macosx swiftc -swift-version 5 -typecheck -target arm64-apple-macos13.0 -I "$(XPC_SHIM_DIR)" -I "$(IRISIN_SHIM_DIR)" $$kit_flags -I "$$toolhost_modules" \
		$$(find "$(ROOT_DIR)/Shared/Protocol" "$(ROOT_DIR)/Apelind" -name '*.swift' | sort) "$(ROOT_DIR)/Shared/RoothideRoot.swift" && \
	echo "ok: apelind typechecks for macOS" && \
	swift build --package-path "$(APELINKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" --product apelin-environment-harness && \
	environment_harness="$$(swift build --package-path "$(APELINKIT)" --scratch-path "$(SWIFTPM_SCRATCH)" --show-bin-path)/apelin-environment-harness" && \
	"$(HOST_TESTS)" session-host "$$modules" "$$environment_harness" && echo "ok: session host tests (toolchain setup end to end included)" && \
	for worker in "$(ROOT_DIR)"/Workers/*/; do \
		flags="$$kit_flags"; \
		grep -qE '^import (ApelinDiagnosticsWorker|ApelinLogReaderWorker)$$' "$$worker"*.swift && flags="$$(module_flags "$(DIAGNOSTICS_SCRATCH)")"; \
		grep -qE '^import ApelinAgentWorker$$' "$$worker"*.swift && flags="$$(module_flags "$(AGENT_SCRATCH)")"; \
		xcrun --sdk macosx swiftc -swift-version 5 -typecheck -target arm64-apple-macos14.0 $$flags \
			$$(find "$$worker" -name '*.swift' | sort) \
			|| { echo "error: $${worker#$(ROOT_DIR)/} does not typecheck for macOS" >&2; exit 1; }; \
	done && echo "ok: the workers typecheck for macOS"

IOS_BUILD = XCBUILD_LABEL=build-ios $(XCODEBUILD) \
	-configuration "$(CONFIGURATION)" -destination "$(DEVICE_DESTINATION)" \
	ARCHS=arm64 ONLY_ACTIVE_ARCH=YES ENABLE_DEBUG_DYLIB=NO build

ifeq ($(SKIP_HARNESS),1)
build: sdk-tier check
else
build: sdk-tier check harness
endif
	$(IOS_BUILD)
	@"$(STRINGS_CHECK)" catalog-keys \
		"$(ROOT_DIR)/Apelin/Resources/Localizable.xcstrings" "$(TARGET_INTERMEDIATES)/Apelin.build" \
		"$(ROOT_DIR)/Widgets/Extension/Resources/Localizable.xcstrings" "$(TARGET_INTERMEDIATES)/ApelinWidgets.build"

_package:
	@sdk="$$(xcrun vtool -show-build "$(APP_BUNDLE)/Apelin" | awk '$$1 == "sdk" { print $$2; exit }')"; \
	if [[ -z "$$sdk" || "$$(printf '%s\n%s\n' "$(IOS_SDK_TIER)" "$$sdk" | sort -V | head -n1)" != "$(IOS_SDK_TIER)" ]]; then \
		echo "error: Apelin.app is linked against iOS $${sdk:-unknown} SDK, older than $(IOS_SDK_TIER)" >&2; exit 65; \
	fi
	CONFIGURATION="$(CONFIGURATION)" "$(DEB_PACKAGER)" \
		"$(APP_BUNDLE)" "$(DAEMON_BINARY)" "$(CONTROL_TEMPLATE)" \
		"$(ENTITLEMENTS)" "$(DAEMON_ENTITLEMENTS)" "$(LAUNCH_DAEMON)" \
		"$(DEB_OUTPUT)" "$(PACKAGE_ID)" "$(APP_VERSION)" \
		"$(PACKAGE_ARCHITECTURE)" "$(PACKAGE_PREFIX)" "$(FLAVOR)" "$(PRODUCTS_DIR)"

deb: build
	@$(MAKE) --no-print-directory _package FLAVOR="$(FLAVOR)" BUILD_NUMBER="$(BUILD_NUMBER)"

deb-roothide:
	@$(MAKE) --no-print-directory FLAVOR=roothide deb

deb-rootless:
	@$(MAKE) --no-print-directory FLAVOR=rootless deb

deb-all: build
	@$(MAKE) --no-print-directory _package FLAVOR=roothide BUILD_NUMBER="$(BUILD_NUMBER)"
	@$(MAKE) --no-print-directory _package FLAVOR=rootless BUILD_NUMBER="$(BUILD_NUMBER)"
	@$(MAKE) --no-print-directory deb-extensions deb-agent-tools template-archive

template-archive:
	python3 -I -B "$(TEMPLATES_CHECK)" --archive --version "$(APP_VERSION)" --output "$(PACKAGES_DIR)"

deb-extensions:
	"$(EXTENSIONS_PACKAGER)" "$(PACKAGES_DIR)" roothide rootless

deb-agent-tools:
	SCRATCH_PATH="$(AGENT_TOOLS_SCRATCH)" "$(AGENT_TOOLS_BUILDER)" "$(PACKAGES_DIR)"

install: deb
	@$(DIRECT_DEVICE_ENV) "$(DEVICE_TOOL)" install "$(DEB_OUTPUT)" --launch

vphone:
	@host=$(call shell_word,$(VPHONE_HOST)); \
	[[ -n "$$host" ]] || host="$$(VPHONE=$(call shell_word,$(VPHONE)) DEVICE_HOST= "$(DEVICE_TOOL)" address)" || exit 69; \
	$(MAKE) --no-print-directory install FLAVOR=roothide DEVICE_HOST="$$host" DEVICE_PORT=22

install-app: sdk-tier
	$(IOS_BUILD)
	@$(DIRECT_DEVICE_ENV) "$(DEVICE_TOOL)" install --app "$(APP_BUNDLE)" --launch

vphone-app:
	@host=$(call shell_word,$(VPHONE_HOST)); \
	[[ -n "$$host" ]] || host="$$(VPHONE=$(call shell_word,$(VPHONE)) DEVICE_HOST= "$(DEVICE_TOOL)" address)" || exit 69; \
	$(MAKE) --no-print-directory install-app FLAVOR=roothide DEVICE_HOST="$$host" DEVICE_PORT=22

old-runtime:
	@"$(ROOT_DIR)/Scripts/old-runtime/check.sh"

device-status:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" status

device-install:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" install --all

device-test:
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" suite $(call shell_word,$(SUITE))

device-run:
	@test -n "$(SCRIPT)" || { echo "usage: make device-run SCRIPT='i1-smoke terminal'" >&2; exit 64; }
	@$(DEVICE_TOOL_ENV) "$(DEVICE_TOOL)" run $(SCRIPT)

clean:
	@test -n "$(DERIVED_DATA)" && test -n "$(ROOT_DIR)" \
		|| { echo "error: DERIVED_DATA and ROOT_DIR must name folders; refusing to remove anything" >&2; exit 64; }
	rm -rf -- "$(DERIVED_DATA)" "$(ROOT_DIR)/build/Packages"
