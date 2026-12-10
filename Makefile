# SPDX-License-Identifier: GPL-2.0-only
.PHONY: build install install-examples uninstall test test-extensions test-nerdctl teardown clean help

CNI_BIN_DIR  := /opt/cni/bin
CNI_CONF_DIR := /etc/cni/net.d
# BPF objects, manifests, setup hooks and tools (the plugins' bpfDir).
# build/ mirrors it exactly, so the tests run against build/.
LIB_DIR      := /usr/local/lib/netkit-simple-cni
BUILD        := build

CLANG      ?= clang
CC         ?= cc
BPF_CFLAGS := -O2 -g -Wall -target bpf -Ibpf -I/usr/include/$(shell uname -m)-linux-gnu

PLUGINS    := pkg/netkit-simple-cni pkg/netkit-ext
CNI_CONFIG := pkg/netkit-simple-cni.conflist
INSTALLED_CONFIG := $(CNI_CONF_DIR)/20-netkit-simple.conflist

EXTENSIONS := $(notdir $(wildcard extensions/*))
OBJECTS    := $(BUILD)/nk_fwd.bpf.o $(foreach e,$(EXTENSIONS),$(BUILD)/$(e).bpf.o)
MANIFESTS  := $(BUILD)/nk_fwd.json $(foreach e,$(EXTENSIONS),$(BUILD)/$(e).json)
HOOKS      := $(foreach h,$(wildcard extensions/*/*-setup),$(BUILD)/$(notdir $(h)))
TOOLS      := $(BUILD)/nk-attach $(BUILD)/nk-load

help:
	@echo "Available targets:"
	@echo "  build             - compile the base datapath, the extensions and nk-attach into build/"
	@echo "  install           - build, then install both plugins, build/ and the default config"
	@echo "  install-examples  - also install the example networks"
	@echo "  uninstall         - remove everything install and install-examples put in place"
	@echo "  test              - netns acceptance suite on every example config (root)"
	@echo "  test-extensions   - the same suite with nk_null chained, plus the nk_isolate suite (root)"
	@echo "  test-nerdctl      - nerdctl acceptance suite (root, needs nerdctl)"
	@echo "  teardown          - remove all host state the plugins created"
	@echo "  clean             - remove build/"

build: $(OBJECTS) $(MANIFESTS) $(HOOKS) $(TOOLS)

$(BUILD)/nk_fwd.bpf.o: bpf/nk_fwd.bpf.c bpf/nk_bpf.h bpf/nk_abi.h
	@mkdir -p $(BUILD)
	$(CLANG) $(BPF_CFLAGS) -c $< -o $@

$(BUILD)/nk_fwd.json: bpf/nk_fwd.json
	@mkdir -p $(BUILD)
	cp $< $@

# One set of rules per directory under extensions/ (make substitutes only one
# % per prerequisite, so extensions/%/%.bpf.c can't be a pattern rule).
define EXTENSION_RULES
$(BUILD)/$(1).bpf.o: extensions/$(1)/$(1).bpf.c bpf/nk_bpf.h bpf/nk_abi.h
	@mkdir -p $(BUILD)
	$$(CLANG) $$(BPF_CFLAGS) -c $$< -o $$@
$(BUILD)/$(1).json: extensions/$(1)/$(1).json
	@mkdir -p $(BUILD)
	cp $$< $$@
endef
$(foreach e,$(EXTENSIONS),$(eval $(call EXTENSION_RULES,$(e))))

$(BUILD)/%-setup: $(wildcard extensions/*/*-setup)
	@mkdir -p $(BUILD)
	install -m 0755 $(filter %/$(notdir $@),$^) $@

$(BUILD)/nk-attach: tools/nk-attach.c
	@mkdir -p $(BUILD)
	$(CC) -O2 -Wall -o $@ $<

$(BUILD)/nk-load: tools/nk-load
	@mkdir -p $(BUILD)
	install -m 0755 $< $@

install: build
	install -D -m 0755 pkg/netkit-simple-cni $(CNI_BIN_DIR)/netkit-simple-cni
	install -D -m 0755 pkg/netkit-ext $(CNI_BIN_DIR)/netkit-ext
	install -D -m 0644 $(CNI_CONFIG) $(INSTALLED_CONFIG)
	install -d $(LIB_DIR)
	cp -p $(OBJECTS) $(MANIFESTS) $(HOOKS) $(TOOLS) $(LIB_DIR)/
	@echo "Plugins: $(CNI_BIN_DIR)/netkit-simple-cni, $(CNI_BIN_DIR)/netkit-ext"
	@echo "Config:  $(INSTALLED_CONFIG)"
	@echo "BPF:     $(LIB_DIR)/ ($(notdir $(OBJECTS)))"

EXAMPLE_CONFS := 21-netkit-l2 22-veth-routed 23-netkit-bpf 24-netkit-l2-bpf 25-veth-bpf \
                 26-veth-bpf-nopeer 27-netkit-bpf-isolate

install-examples: install
	install -m 0644 examples/netkit-l2.conflist          $(CNI_CONF_DIR)/21-netkit-l2.conflist
	install -m 0644 examples/veth-routed.conflist        $(CNI_CONF_DIR)/22-veth-routed.conflist
	install -m 0644 examples/netkit-bpf.conflist         $(CNI_CONF_DIR)/23-netkit-bpf.conflist
	install -m 0644 examples/netkit-l2-bpf.conflist      $(CNI_CONF_DIR)/24-netkit-l2-bpf.conflist
	install -m 0644 examples/veth-bpf.conflist           $(CNI_CONF_DIR)/25-veth-bpf.conflist
	install -m 0644 examples/veth-bpf-nopeer.conflist    $(CNI_CONF_DIR)/26-veth-bpf-nopeer.conflist
	install -m 0644 examples/netkit-bpf-isolate.conflist $(CNI_CONF_DIR)/27-netkit-bpf-isolate.conflist

uninstall:
	rm -rf $(LIB_DIR)
	rm -f $(CNI_BIN_DIR)/netkit-simple-cni $(CNI_BIN_DIR)/netkit-ext $(INSTALLED_CONFIG) \
	      $(foreach c,$(EXAMPLE_CONFS),$(CNI_CONF_DIR)/$(c).conflist)

test: build
	tests/netns-acceptance.sh pkg/netkit-simple-cni.conflist
	tests/netns-acceptance.sh examples/netkit-l2.conflist
	tests/netns-acceptance.sh examples/veth-routed.conflist
	tests/netns-acceptance.sh examples/netkit-bpf.conflist
	tests/netns-acceptance.sh examples/netkit-l2-bpf.conflist
	tests/netns-acceptance.sh examples/veth-bpf.conflist
	tests/netns-acceptance.sh examples/veth-bpf-nopeer.conflist

test-extensions: build
	EXTENSIONS=nk_null tests/netns-acceptance.sh examples/netkit-bpf.conflist
	EXTENSIONS=nk_null tests/netns-acceptance.sh examples/netkit-l2-bpf.conflist
	EXTENSIONS=nk_null tests/netns-acceptance.sh examples/veth-bpf.conflist
	tests/isolate-acceptance.sh

test-nerdctl:
	tests/nerdctl-acceptance.sh

teardown:
	scripts/host-teardown.sh --all

clean:
	rm -rf $(BUILD)
