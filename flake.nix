{
  description = "A non-pure Rootless podman tools for Nixos";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    test-vm = {
      url = "github:jimurrito/nixos-test-vm";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    burenix.url = "git+https://forgejo.immerhouse.com/jimurrito/burenix";
  };
  #
  outputs =
    {
      self,
      nixpkgs,
      test-vm,
      burenix,
      ...
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
    in
    {
      #
      # podmanix only; use this if burenix is already imported elsewhere
      nixosModules.podmanix.imports = [
        ./src/options.nix
        ./src/config.nix
      ];
      # podmanix + burenix
      nixosModules.default.imports = [
        burenix.nixosModules.default
        self.nixosModules.podmanix
      ];
      #
      # VM test: `nix flake check` / `nix build .#checks.x86_64-linux.vm`
      checks.${system}.vm = import ./tests/vm.nix {
        inherit pkgs;
        module = self.nixosModules.default;
      };
      #
      # Interactive TestVM
      nixosConfigurations = {
        test-vm = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            (import test-vm.baselineConfig { memorySize = 4096; })
            self.nixosModules.default
            # test config
            {
              users.users.user.extraGroups = [
                "burenix"
                "podmanix"
              ];
              services.podmanix = {
                enable = true;
                backups = {
                  enable = true;
                  encryption = {
                    enable = true;
                    keyPath = "/etc/hostname";
                  };
                  targetDirs = [
                    "/var/backups"
                    "/opt/backups"
                  ];
                };
                updates.enable = true;
                services.myapp = {
                  enable = true;
                  compose.services.nginx = {
                    image = "docker.io/library/nginx:latest";
                    ports = [ "8080:80" ];
                    volumes = [ "/srv/myapp:/usr/share/nginx/html:ro" ];
                  };
                  dataDirs = [ "/srv/myapp" ];
                  firewall.allowedTCPPorts = [ 8080 ];
                  backups.enable = true;
                };
              };
            }
            #
          ];
        };
      };
    };
}
