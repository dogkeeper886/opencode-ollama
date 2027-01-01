# opencode-ollama: install the launcher, manage config files, and probe OpenCode.
# Run `make` for the targets. Override BINDIR on the command line, e.g.
# `make install BINDIR=/usr/local/bin`; move config files with XDG_CONFIG_HOME.

SHELL := /bin/bash
BINDIR ?= $(HOME)/bin
ifeq ($(origin CONFIG_DIR),command line)
$(error set XDG_CONFIG_HOME, not CONFIG_DIR: opencode-ollama.sh reads only XDG_CONFIG_HOME)
endif
CONFIG_DIR := $(or $(XDG_CONFIG_HOME),$(HOME)/.config)/opencode-ollama
CONFIG := $(CONFIG_DIR)/config
SCRIPT := $(CURDIR)/opencode-ollama.sh
LINK := $(BINDIR)/opencode-ollama
SCRIPTS := opencode-ollama.sh lib/ollama.sh lib/opencode.sh scripts/merge-conf.sh scripts/probe-opencode.sh

.DEFAULT_GOAL := help
.PHONY: help install uninstall config check probe gui

help: ## Show this help
	@echo "Usage: make <target>"
	@echo
	@awk 'BEGIN { FS = ":.*## " } /^[a-z]+:.*## / { printf "  %-10s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo
	@echo "  BINDIR     = $(BINDIR)"
	@echo "  CONFIG_DIR = $(CONFIG_DIR)"

install: ## Link opencode-ollama.sh into BINDIR as opencode-ollama
	@if [ -e "$(LINK)" ] || [ -L "$(LINK)" ]; then \
	  if [ "$$(readlink "$(LINK)")" != "$(SCRIPT)" ]; then \
	    echo "$(LINK) exists and is not a link to $(SCRIPT); left it" >&2; exit 1; \
	  fi; \
	fi
	@mkdir -p "$(BINDIR)"
	@ln -sfn "$(SCRIPT)" "$(LINK)"
	@echo "linked $(LINK) -> $(SCRIPT)"

uninstall: ## Remove the opencode-ollama link from BINDIR
	@if [ "$$(readlink "$(LINK)")" = "$(SCRIPT)" ]; then \
	  rm "$(LINK)" && echo "removed $(LINK)"; \
	else \
	  echo "$(LINK) is not a link to $(SCRIPT); left it"; \
	fi

config: ## Create config and load.conf in CONFIG_DIR, or update them and keep your values
	@./scripts/merge-conf.sh config.example.conf "$(CONFIG)"
	@./scripts/merge-conf.sh load.conf "$(CONFIG_DIR)/load.conf"

check: ## Check bash syntax, Python syntax, and shellcheck when installed
	@for f in $(SCRIPTS); do bash -n "$$f" || exit 1; done && echo "bash -n: ok"
	@python3 -m py_compile web/server.py && echo "py_compile: ok"
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SCRIPTS) && echo "shellcheck: ok"; \
	else echo "shellcheck: not installed, skipped"; fi

probe: ## Validate generated OpenCode config and detect built-in skill/tool drift
	@./scripts/probe-opencode.sh

gui: ## Start the local launcher Web GUI (works even with no config yet)
	@python3 web/server.py
