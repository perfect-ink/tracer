PROJECT := Tracer.xcodeproj
SCHEME := TracerApp
APP_NAME := Tracer
BUILD_DIR := build
DEBUG_APP := $(BUILD_DIR)/Debug/$(APP_NAME).app
RELEASE_APP := $(BUILD_DIR)/Release/$(APP_NAME).app
INSTALL_APP := /Applications/$(APP_NAME).app
APPEX_NAME := TracerExtension.appex
PLUGIN_DIRS := /Library/Audio/Plug-Ins $(HOME)/Library/Audio/Plug-Ins
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.DEFAULT_GOAL := all
.PHONY: all setup generate dev build test clean open close install uninstall reinstall install-open live-script help

##@ Help

all: setup dev ## Default: setup, then dev

help: ## Show every target, grouped by category
	@awk 'BEGIN {FS = ":.*## "} /^##@/ { printf "\n%s\n", substr($$0, 5) } /^[a-zA-Z_-]+:.*## / { printf "  make %-12s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

##@ Building

setup: ## Install XcodeGen if missing and generate the Xcode project
	command -v xcodegen >/dev/null 2>&1 || brew install xcodegen
	xcodegen generate

generate: ## Regenerate the Xcode project from project.yml
	xcodegen generate

dev: generate close ## Delete the old Debug build, build, then open it
	rm -rf $(BUILD_DIR)/Debug
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug CONFIGURATION_BUILD_DIR="$(CURDIR)/$(BUILD_DIR)/Debug" build
	open $(DEBUG_APP)

build: generate ## Release build
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release CONFIGURATION_BUILD_DIR="$(CURDIR)/$(BUILD_DIR)/Release" build

DSP_TESTS := $(BUILD_DIR)/tests/TracerDSPTests

test: ## Run the DSP, Live script and (on a Mac) Swift tests
	@mkdir -p $(BUILD_DIR)/tests
	$(CXX) -std=c++20 -O2 -Wall -Wextra -ITracerExtension/DSP Tests/TracerDSPTests.cpp TracerExtension/DSP/PsolaRenderer.cpp TracerExtension/DSP/LiveCorrector.cpp TracerExtension/DSP/YinPitchDetector.cpp TracerExtension/DSP/SwiftF0.cpp -o $(DSP_TESTS)
	./$(DSP_TESTS)
	python3 Tests/test_live_script.py
ifeq ($(shell uname),Darwin)
	swiftc -swift-version 5 -cxx-interoperability-mode=default -Xcc -std=c++20 -import-objc-header TracerExtension/DSP/EditModel.hpp \
		TracerExtension/Editor/TracedNote.swift TracerExtension/Editor/NoteCorrection.swift TracerExtension/Editor/EditState.swift \
		TracerExtension/Editor/VoiceRange.swift TracerExtension/Editor/OctaveVotes.swift \
		Tests/EditStateTests.swift -parse-as-library -o $(BUILD_DIR)/tests/EditStateTests
	./$(BUILD_DIR)/tests/EditStateTests
	swiftc -swift-version 5 TracerExtension/Editor/MachineControl.swift Tests/MachineControlTests.swift -parse-as-library -o $(BUILD_DIR)/tests/MachineControlTests
	./$(BUILD_DIR)/tests/MachineControlTests
endif

clean: ## Remove build/
	rm -rf $(BUILD_DIR)

open: ## Open the dev (Debug) app
	open $(DEBUG_APP)

close: ## Quit the running app
	pkill -x $(APP_NAME) || true

##@ Production

install: build ## Release build, installed to /Applications
	rm -rf $(INSTALL_APP)
	cp -R $(RELEASE_APP) $(INSTALL_APP)

# macOS registers the plugin from any copy of the app, build/ included, so
# every copy has to be unregistered and removed for hosts to stop listing it.
uninstall: close ## Quit and remove the app and its plugin, dev builds included
	@for app in "$(INSTALL_APP)" "$(CURDIR)/$(DEBUG_APP)" "$(CURDIR)/$(RELEASE_APP)"; do \
		[ -d "$$app" ] || continue; \
		echo "Removing $$app"; \
		pluginkit -r "$$app/Contents/PlugIns/$(APPEX_NAME)"; \
		$(LSREGISTER) -u "$$app"; \
		rm -rf "$$app"; \
	done
	@for appex in "$(CURDIR)"/$(BUILD_DIR)/*/$(APPEX_NAME); do \
		[ -d "$$appex" ] || continue; \
		echo "Removing $$appex"; \
		pluginkit -r "$$appex" >/dev/null 2>&1; \
		rm -rf "$$appex"; \
	done
	@# Plug-in folders, for a copy put there by hand or by another build. The
	@# bundle ID check leaves other makers' plug-ins of the same name alone.
	@for dir in $(PLUGIN_DIRS); do \
		for plugin in "$$dir"/*/$(APP_NAME).*; do \
			id=$$(defaults read "$$plugin/Contents/Info" CFBundleIdentifier 2>/dev/null); \
			case "$$id" in com.tracer.*) ;; *) continue ;; esac; \
			echo "Removing $$plugin"; \
			if [ -w "$${plugin%/*}" ]; then rm -rf "$$plugin"; else sudo rm -rf "$$plugin"; fi || exit 1; \
		done; \
	done

reinstall: uninstall install ## Uninstall, then install

install-open: close install ## Install, then open the installed app
	open $(INSTALL_APP)

# Live's User Library, which can be moved in Live's settings (Library).
LIVE_LIBRARY ?= $(HOME)/Music/Ableton/User Library

live-script: ## Install the script that lets Tracer move Live's playhead (LIVE_LIBRARY=path)
	@test -d "$(LIVE_LIBRARY)" || { echo "No Live User Library at $(LIVE_LIBRARY). Pass LIVE_LIBRARY=path."; exit 1; }
	mkdir -p "$(LIVE_LIBRARY)/Remote Scripts/Tracer"
	cp LiveScript/Tracer/__init__.py "$(LIVE_LIBRARY)/Remote Scripts/Tracer/"
	@echo "Restart Live, then choose Tracer as a Control Surface with Tracer Playhead as its Input and Output."

##@ Agent rules

AGENT_RULES ?= $(HOME)/Sites/agent-rules

rules: ## Sync shared agent rules from agent-rules into docs/rules/
	@$(AGENT_RULES)/bin/agent-rules sync "$(CURDIR)"

rules-check: ## Show what `make rules` would change (exit 1 if anything)
	@$(AGENT_RULES)/bin/agent-rules check "$(CURDIR)"
