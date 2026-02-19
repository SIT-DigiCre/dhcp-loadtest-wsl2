{
  description = "DHCP load test automation for WSL2";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        
        # Python environment with required version
        pythonEnv = pkgs.python311.withPackages (ps: with ps; [
          # Add Python dependencies here if needed in the future
        ]);

      in
      {
        devShells.default = pkgs.mkShell {
          buildInputs = with pkgs; [
            # Python and uv
            pythonEnv
            uv

            # QEMU and virtualization
            qemu
            qemu_kvm
            qemu-utils

            # Networking tools
            dnsmasq
            iperf3
            iproute2
            bridge-utils
            iptables-legacy

            # Cloud image utilities
            cloud-utils
            cdrkit

            # DHCP client
            dhcpcd

            # Utilities
            jq
            bash
            gnumake

            # Optional: for shellcheck
            shellcheck
          ];

          shellHook = ''
            echo "dhcp-loadtest-wsl2 development environment"
            echo ""
            echo "Available commands:"
            echo "  make help       - Show all available targets"
            echo "  make smoke      - Run smoke test (2VMs)"
            echo "  uv run python host/run_vms.py --help"
            echo ""
            echo "Note: KVM requires /dev/kvm access (may need to run outside nix-shell)"
            echo "      Setup/teardown commands require sudo"
            echo ""
          '';

          # Environment variables
          PYTHON = "${pythonEnv}/bin/python";
          UV = "${pkgs.uv}/bin/uv";
        };

        # Default package (not really applicable here, but can be useful)
        packages.default = pkgs.stdenv.mkDerivation {
          pname = "dhcp-loadtest-wsl2";
          version = "0.1.0";
          src = ./.;
          
          buildInputs = [ pkgs.makeWrapper pythonEnv ];
          
          installPhase = ''
            mkdir -p $out/bin $out/share/dhcp-loadtest-wsl2
            
            # Copy all scripts and configs
            cp -r host guest $out/share/dhcp-loadtest-wsl2/
            cp Makefile README.md pyproject.toml uv.lock $out/share/dhcp-loadtest-wsl2/ || true
            
            # Create wrapper scripts for main commands
            makeWrapper ${pythonEnv}/bin/python $out/bin/dhcp-loadtest-run-vms \
              --add-flags "$out/share/dhcp-loadtest-wsl2/host/run_vms.py"
            
            makeWrapper ${pythonEnv}/bin/python $out/bin/dhcp-loadtest-run-netns-clients \
              --add-flags "$out/share/dhcp-loadtest-wsl2/host/run_netns_clients.py"
            
            makeWrapper ${pythonEnv}/bin/python $out/bin/dhcp-loadtest-collect-results \
              --add-flags "$out/share/dhcp-loadtest-wsl2/host/collect_results.py"
          '';
          
          meta = with pkgs.lib; {
            description = "DHCP load test automation for WSL2";
            license = licenses.free;
            platforms = platforms.linux;
          };
        };
      }
    );
}
