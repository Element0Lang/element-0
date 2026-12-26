# ################################################################################
# # Configuration and Variables
# ################################################################################
ZIG    ?= $(shell echo ~/.local/share/zig/0.17.0/zig || which zig)
BUILD_TYPE    ?= Debug
BUILD_OPTS      = -Doptimize=$(BUILD_TYPE)
JOBS          ?= $(shell nproc || echo 2)
SRC_DIR       := src
EXAMPLES_DIR  := examples
TOOLS_DIR 	  := tools
BUILD_DIR     := zig-out
CACHE_DIR     := .zig-cache
BINARY_NAME   := example
RELEASE_MODE := ReleaseSafe
TEST_FLAGS := --summary all #--verbose
JUNK_FILES := *.o *.obj *.dSYM *.dll *.so *.dylib *.a *.lib *.pdb temp/

# Automatically find all example names
ZIG_EXAMPLES  := $(patsubst %.zig,%,$(notdir $(wildcard examples/zig/*.zig)))
ELZ_EXAMPLES  := $(wildcard examples/elz/*.elz)
BENCH_FILES   := $(wildcard benches/bench-*.elz)
EXAMPLE       ?= all
ELZ_EXAMPLE   ?= all
BENCH         ?= all
BENCH_ITERS   ?= 3
BENCH_BUILD_TYPE ?= ReleaseFast
BENCH_OUT     ?= zig-out/bench-results.json
BENCH_BASELINE ?=

SHELL         := /usr/bin/env bash
.SHELLFLAGS   := -eu -o pipefail -c

################################################################################
# Targets
################################################################################

.PHONY: all help build rebuild run run-elz bench bench-report build-wasm run-wasm build-mcu test test-elz test-conformance test-prop test-integ test-all release clean lint format docs serve-docs shell install-deps setup-hooks test-hooks
.DEFAULT_GOAL := help

help: ## Show the help messages for all targets
	@echo "Usage: make <target>"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*## .*$$' Makefile | \
	awk 'BEGIN {FS = ":.*## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

all: clean format lint build docs test test-elz run run-elz

init: ## Initialize a new Zig project
	@echo "Initializing a new Zig project..."
	@$(ZIG) init

build: ## Build project (like 'make build BUILD_TYPE=ReleaseSafe')
	@echo "Building project in $(BUILD_TYPE) mode with $(JOBS) concurrent jobs..."
	@$(ZIG) build $(BUILD_OPTS) -j$(JOBS)

rebuild: clean build  ## clean and build

run: ## Run a Zig example (like 'make run EXAMPLE=e1_ffi_1')
	@if [ "$(EXAMPLE)" = "all" ]; then \
	   echo "--> Running all Zig examples..."; \
	   fail=0; \
	   for ex in $(ZIG_EXAMPLES); do \
	      echo ""; \
	      echo "--> Running '$$ex'"; \
	      $(ZIG) build run-$$ex $(BUILD_OPTS) || { echo "FAILED: $$ex"; fail=1; }; \
	   done; \
	   exit $$fail; \
	else \
	   echo "--> Running Zig example: $(EXAMPLE)"; \
	   $(ZIG) build run-$(EXAMPLE) $(BUILD_OPTS); \
	fi

run-elz: build ## Run a Lisp example (like 'make run-elz ELZ_EXAMPLE=e1-cons-car-cdr')
	@if [ "$(ELZ_EXAMPLE)" = "all" ]; then \
	   echo "--> Running all Lisp examples..."; \
	   fail=0; \
	   for ex in $(ELZ_EXAMPLES); do \
	      echo ""; \
	      echo "--> Running '$$ex'"; \
	      ./zig-out/bin/elz-repl --file $$ex || { echo "FAILED: $$ex"; fail=1; }; \
	   done; \
	   exit $$fail; \
	else \
	   echo "--> Running Lisp example: $(ELZ_EXAMPLE)"; \
	   ./zig-out/bin/elz-repl --file examples/elz/$(ELZ_EXAMPLE).elz; \
	fi

bench: ## Run the Element 0 benchmarks (like 'make bench BENCH=bench-tak BENCH_ITERS=20')
	@$(ZIG) build -Doptimize=$(BENCH_BUILD_TYPE) -j$(JOBS)
	@if [ "$(BENCH)" = "all" ]; then \
	   echo "--> Running all benchmarks ($(BENCH_ITERS) iterations each)..."; \
	   for f in $(BENCH_FILES); do \
	      ./zig-out/bin/elz-repl --bench $(BENCH_ITERS) --file $$f; \
	   done; \
	else \
	   ./zig-out/bin/elz-repl --bench $(BENCH_ITERS) --file benches/$(BENCH).elz; \
	fi

bench-report: ## Run benchmarks and write a JSON report (optional BENCH_OUT, BENCH_BASELINE)
	@$(ZIG) build -Doptimize=$(BENCH_BUILD_TYPE) -j$(JOBS)
	@python3 tools/run_benches.py --iters $(BENCH_ITERS) --output $(BENCH_OUT) $(if $(BENCH_BASELINE),--compare $(BENCH_BASELINE),)

build-wasm: ## Build the library and examples for wasm32-wasi into zig-out/wasm
	@echo "Building for wasm32-wasi..."
	@$(ZIG) build -Dtarget=wasm32-wasi -Doptimize=ReleaseSmall --prefix zig-out/wasm

run-wasm: build-wasm ## Run a wasm example under Node's WASI (like 'make run-wasm EXAMPLE=e1_ffi_pow')
	@node --no-warnings tools/run_wasi.mjs zig-out/wasm/bin/$(EXAMPLE).wasm

build-mcu: ## Build the static library for Cortex-M33 freestanding into zig-out/mcu
	@echo "Building for thumb-freestanding-eabi (cortex_m33)..."
	@$(ZIG) build -Dtarget=thumb-freestanding-eabi -Dcpu=cortex_m33 -Doptimize=ReleaseSmall --prefix zig-out/mcu

repl: ## Start the REPL
	@echo "Starting the REPL..."
	@$(ZIG) build repl $(BUILD_OPTS)

test: ## Run tests
	@echo "Running tests..."
	@$(ZIG) build test $(BUILD_OPTS) -j$(JOBS) $(TEST_FLAGS)

test-elz: ## Run Element 0 standard library tests
	@echo "Running Element 0 standard library tests..."
	@$(ZIG) build test-elz $(BUILD_OPTS) -j$(JOBS) $(TEST_FLAGS)

test-conformance: build ## Run the vendored R7RS conformance suite and report a score
	@echo "Running the R7RS conformance suite..."
	@./zig-out/bin/elz-repl --file tests/r7rs_conformance.elz | tail -6

test-prop: ## Run property-based tests
	@echo "Running property-based tests..."
	@$(ZIG) build test-prop $(BUILD_OPTS) -j$(JOBS) $(TEST_FLAGS)

test-integ: ## Run integration tests
	@echo "Running integration tests..."
	@$(ZIG) build test-integ $(BUILD_OPTS) -j$(JOBS) $(TEST_FLAGS)

test-all: ## Run all tests (unit, property, integration, and elz)
	@echo "Running all tests..."
	@$(ZIG) build test-all $(BUILD_OPTS) -j$(JOBS) $(TEST_FLAGS)

release: ## Build in Release mode
	@echo "Building the project in Release mode..."
	@$(MAKE) build BUILD_TYPE=$(RELEASE_MODE)

clean: ## Remove docs, build artifacts, and cache directories
	@echo "Removing build artifacts, cache, generated docs, and junk files..."
	@rm -rf $(BUILD_DIR) $(CACHE_DIR) $(JUNK_FILES) docs/zig-api site public

lint: ## Check code style and formatting of Zig files
	@echo "Running code style checks..."
	@$(ZIG) fmt --check $(SRC_DIR) $(EXAMPLES_DIR) $(TOOLS_DIR)

format: ## Format Zig files
	@echo "Formatting Zig files..."
	@$(ZIG) fmt .

docs: ## Build the documentation site (MkDocs plus the generated Zig API docs) into site/
	@echo "Generating API documentation..."
	@$(ZIG) build docs
	@echo "Building the documentation site..."
	@uv sync --extra docs
	@uv run mkdocs build

serve-docs: ## Serve the documentation site locally with live reload
	@echo "Serving the documentation site locally..."
	@$(ZIG) build docs
	@uv sync --extra docs
	@uv run mkdocs serve

shell: ## Enter the Nix development shell (defined in flake.nix)
	@command -v nix >/dev/null 2>&1 || { echo "nix is not installed; see https://nixos.org/download"; exit 1; }
	@nix develop

install-deps: ## Install system dependencies (for Debian-based systems)
	@echo "Installing system dependencies..."
	@sudo apt-get update
	@sudo apt-get install -y make llvm snapd
	@sudo snap install zig --beta --classic

setup-hooks: ## Install Git hooks (pre-commit and pre-push)
	@echo "Setting up Git hooks..."
	@if ! command -v pre-commit &> /dev/null; then \
	   echo "pre-commit not found. Please install it using 'pip install pre-commit'"; \
	   exit 1; \
	fi
	@pre-commit install --hook-type pre-commit
	@pre-commit install --hook-type pre-push
	@pre-commit install-hooks

test-hooks: ## Test Git hooks on all files
	@echo "Testing Git hooks..."
	@pre-commit run --all-files --show-diff-on-failure
