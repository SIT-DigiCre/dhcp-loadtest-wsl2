SHELL := $(shell which bash)
.SHELLFLAGS := -eu -o pipefail -c

.DEFAULT_GOAL := help

UV ?= uv

# Test parameters
COUNT ?= 2
LEASES_PER_VM ?= 30
IPERF_SAMPLES ?= 3
TIMEOUT_SEC ?= 600

# Plan B parameters
CLIENTS ?= 300

# 1 = enable NAT uplink in setup_testnet.sh (default)
NAT ?= 1

# External DHCP mode (connect to host network instead of internal dnsmasq)
# Set EXTERNAL_DHCP_IFACE to your host network interface (e.g., eth0, wlan0)
EXTERNAL_DHCP_IFACE ?= eth0
# Optionally specify iperf3 server IP (otherwise auto-discovered)
EXTERNAL_IPERF_SERVER ?=

.PHONY: help
help:
	@echo "Targets:"
	@echo "  make image              Download Debian cloud image (images/debian-base.qcow2)"
	@echo "  make setup              Create netns/br0 + start dnsmasq + iperf3 (uses sudo)"
	@echo "  make teardown           Stop processes + delete netns (uses sudo)"
	@echo "  make reset              teardown + setup"
	@echo ""
	@echo "  make vms                Run QEMU VMs (expects netns already set up)"
	@echo "  make smoke              Fetch image + reset + run $(COUNT) VMs + teardown"
	@echo ""
	@echo "  make planb              Run netns-only DHCP clients (expects netns already set up)"
	@echo "  make planb-smoke        Fetch image + reset + run Plan B + teardown"
	@echo ""
	@echo "  make ext-setup          Create external DHCP bridge (connects to host network)"
	@echo "  make ext-teardown       Teardown external DHCP bridge"
	@echo "  make ext-vms            Run VMs in external DHCP mode (expects ext-setup done)"
	@echo "  make ext-smoke          Fetch image + ext-reset + run VMs + ext-teardown"
	@echo ""
	@echo "Variables (override like: make smoke LEASES_PER_VM=5 IPERF_SAMPLES=1):"
	@echo "  COUNT=$(COUNT)"
	@echo "  LEASES_PER_VM=$(LEASES_PER_VM)"
	@echo "  IPERF_SAMPLES=$(IPERF_SAMPLES)"
	@echo "  TIMEOUT_SEC=$(TIMEOUT_SEC)"
	@echo "  CLIENTS=$(CLIENTS)"
	@echo "  NAT=$(NAT)   (0 disables NAT uplink)"
	@echo "  EXTERNAL_DHCP_IFACE=$(EXTERNAL_DHCP_IFACE)   (for ext-* targets)"
	@echo "  EXTERNAL_IPERF_SERVER=$(EXTERNAL_IPERF_SERVER)   (for ext-* targets, optional)"
	@echo ""
	@echo "Outputs:"
	@echo "  out/summary.md"
	@echo "  out/vmXX/result.json"

.PHONY: image
image:
	./host/fetch_debian_image.sh

.PHONY: setup
setup:
	@# Use `sudo env` so NAT var always passes through.
	sudo env TESTNET_ENABLE_NAT=$(NAT) ./host/setup_testnet.sh

.PHONY: teardown
teardown:
	sudo ./host/teardown_testnet.sh

.PHONY: reset
reset:
	@set +e; sudo ./host/teardown_testnet.sh >/dev/null 2>&1; set -e
	sudo env TESTNET_ENABLE_NAT=$(NAT) ./host/setup_testnet.sh

.PHONY: vms
vms:
	$(UV) run python host/run_vms.py \
	  --count $(COUNT) \
	  --leases-per-vm $(LEASES_PER_VM) \
	  --iperf-samples $(IPERF_SAMPLES) \
	  --timeout-sec $(TIMEOUT_SEC) \
	  --clean
	@echo "Wrote: out/summary.md" >&2

.PHONY: smoke
smoke:
	@set -euo pipefail; \
		sudo -v; \
		./host/fetch_debian_image.sh; \
		sudo ./host/teardown_testnet.sh >/dev/null 2>&1 || true; \
		sudo env TESTNET_ENABLE_NAT=$(NAT) ./host/setup_testnet.sh; \
		trap "sudo ./host/teardown_testnet.sh" EXIT; \
		$(UV) run python host/run_vms.py --count $(COUNT) --leases-per-vm $(LEASES_PER_VM) --iperf-samples $(IPERF_SAMPLES) --timeout-sec $(TIMEOUT_SEC) --clean; \
		echo "Wrote: out/summary.md" >&2

.PHONY: planb
planb:
	$(UV) run python host/run_netns_clients.py \
	  --clients $(CLIENTS) \
	  --timeout-sec $(TIMEOUT_SEC) \
	  --clean
	@echo "Wrote: out/nsclients/summary.md" >&2

.PHONY: planb-smoke
planb-smoke:
	@set -euo pipefail; \
		sudo -v; \
		./host/fetch_debian_image.sh; \
		sudo ./host/teardown_testnet.sh >/dev/null 2>&1 || true; \
		sudo env TESTNET_ENABLE_NAT=$(NAT) ./host/setup_testnet.sh; \
		trap "sudo ./host/teardown_testnet.sh" EXIT; \
		$(UV) run python host/run_netns_clients.py --clients $(CLIENTS) --timeout-sec $(TIMEOUT_SEC) --clean; \
		echo "Wrote: out/nsclients/summary.md" >&2
.PHONY: ext-setup
ext-setup:
	@echo "WARNING: This will connect VMs to host network interface $(EXTERNAL_DHCP_IFACE)"
	@echo "WARNING: VMs will send DHCP requests to your network's DHCP server"
	@sleep 2
	sudo env EXTERNAL_DHCP_MODE=1 EXTERNAL_DHCP_IFACE=$(EXTERNAL_DHCP_IFACE) EXTERNAL_IPERF_SERVER=$(EXTERNAL_IPERF_SERVER) ./host/setup_testnet.sh

.PHONY: ext-teardown
ext-teardown:
	sudo ./host/teardown_testnet.sh

.PHONY: ext-reset
ext-reset:
	@set +e; sudo ./host/teardown_testnet.sh >/dev/null 2>&1; set -e
	sudo env EXTERNAL_DHCP_MODE=1 EXTERNAL_DHCP_IFACE=$(EXTERNAL_DHCP_IFACE) EXTERNAL_IPERF_SERVER=$(EXTERNAL_IPERF_SERVER) ./host/setup_testnet.sh

.PHONY: ext-vms
ext-vms:
	EXTERNAL_DHCP_MODE=1 $(UV) run python host/run_vms.py \
	  --count $(COUNT) \
	  --leases-per-vm $(LEASES_PER_VM) \
	  --iperf-samples $(IPERF_SAMPLES) \
	  --timeout-sec $(TIMEOUT_SEC) \
	  --clean
	@echo "Wrote: out/summary.md" >&2

.PHONY: ext-smoke
ext-smoke:
	@set -euo pipefail; \
		sudo -v; \
		./host/fetch_debian_image.sh; \
		sudo ./host/teardown_testnet.sh >/dev/null 2>&1 || true; \
		echo "WARNING: This will connect VMs to host network interface $(EXTERNAL_DHCP_IFACE)" >&2; \
		echo "WARNING: VMs will send DHCP requests to your network's DHCP server" >&2; \
		sleep 2; \
		sudo env EXTERNAL_DHCP_MODE=1 EXTERNAL_DHCP_IFACE=$(EXTERNAL_DHCP_IFACE) EXTERNAL_IPERF_SERVER=$(EXTERNAL_IPERF_SERVER) ./host/setup_testnet.sh; \
		trap "sudo ./host/teardown_testnet.sh" EXIT; \
		EXTERNAL_DHCP_MODE=1 $(UV) run python host/run_vms.py --count $(COUNT) --leases-per-vm $(LEASES_PER_VM) --iperf-samples $(IPERF_SAMPLES) --timeout-sec $(TIMEOUT_SEC) --clean; \
		echo "Wrote: out/summary.md" >&2
