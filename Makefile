.PHONY: install install-examples uninstall test test-nerdctl teardown help

CNI_BIN_DIR  := /opt/cni/bin
CNI_CONF_DIR := /etc/cni/net.d

CNI_PLUGIN := pkg/netkit-simple-cni
CNI_CONFIG := pkg/netkit-simple-cni.conflist

INSTALLED_PLUGIN := $(CNI_BIN_DIR)/netkit-simple-cni
INSTALLED_CONFIG := $(CNI_CONF_DIR)/20-netkit-simple.conflist

help:
	@echo "Available targets:"
	@echo "  install           - install the plugin and the default (netkit l3) config"
	@echo "  install-examples  - also install the netkit-l2 and veth comparison configs"
	@echo "  uninstall         - remove the plugin and every config this repo installs"
	@echo "  test              - run the netns acceptance suite (root, no container runtime)"
	@echo "  test-nerdctl      - run the nerdctl acceptance suite (root, needs nerdctl)"
	@echo "  teardown          - remove all host state the plugin created"

install:
	install -D -m 0755 $(CNI_PLUGIN) $(INSTALLED_PLUGIN)
	install -D -m 0644 $(CNI_CONFIG) $(INSTALLED_CONFIG)
	@echo "Plugin: $(INSTALLED_PLUGIN)"
	@echo "Config: $(INSTALLED_CONFIG)"

install-examples: install
	install -m 0644 examples/netkit-l2.conflist $(CNI_CONF_DIR)/21-netkit-l2.conflist
	install -m 0644 examples/veth-routed.conflist $(CNI_CONF_DIR)/22-veth-routed.conflist

uninstall:
	rm -f $(INSTALLED_PLUGIN) $(INSTALLED_CONFIG) \
	      $(CNI_CONF_DIR)/21-netkit-l2.conflist $(CNI_CONF_DIR)/22-veth-routed.conflist

test:
	tests/netns-acceptance.sh pkg/netkit-simple-cni.conflist
	tests/netns-acceptance.sh examples/netkit-l2.conflist
	tests/netns-acceptance.sh examples/veth-routed.conflist

test-nerdctl:
	tests/nerdctl-acceptance.sh

teardown:
	scripts/host-teardown.sh --all
