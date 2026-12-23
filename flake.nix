{
  description = "yaaaaaaaaaaaaaaaaaaaaa";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    zls = {
      url = "github:zigtools/zls/0.17.x";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    zig2nix = {
      # pinned to the revision zhottem uses (newer ones moved zig.nix)
      url = "github:Cloudef/zig2nix/8c99d4c17ffbd1264279b8484e07a57c71ad8ce8";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
  };

  outputs = inputs:
    inputs.flake-utils.lib.eachDefaultSystem (system: let
      flakePackage = flake: package: flake.packages."${system}"."${package}";

      # - [zig-overlay/sources.json](https://github.com/mitchellh/zig-overlay/blob/main/sources.json)
      zig-env = inputs.zig2nix.zig-env.${system};
      zigv = pkgs.callPackage "${inputs.zig2nix}/zig.nix" rec {
        zigSystem = (zig-env {}).lib.zigDoubleFromString system;
        zigHook = (zig-env {}).zig-hook;
        # - [get info from](https://machengine.org/zig/index.json)
        version = "0.17.0";
        release = {
          "version" = version;
          "x86_64-linux" = {
            "shasum" = "sha256-HL6d+fJ+a3jRTMvKQ7ZwOkBO957xxGPekB1/CI1OICY=";
            "size" = "";
            "zigTarball" = "https://pkg.machengine.org/zig/zig-linux-x86_64-${version}.tar.xz";
            "tarball" = "https://ziglang.org/download/${version}/zig-x86_64-linux-${version}.tar.xz";
          };
        };
      };

      overlays = [
        (self: super: rec {
          zig = zigv.bin;

          zls = (flakePackage inputs.zls "zls").overrideAttrs (old: {
            nativeBuildInputs = [zig];
            buildInputs = [zig];
          });
        })
      ];

      pkgs = import inputs.nixpkgs {
        inherit system;
        inherit overlays;
      };

      env-packages = pkgs:
        (with pkgs; [
          zig
          zls
          rsync
          fzf
          jq
        ]);

      configma-rs = pkgs.rustPlatform.buildRustPackage {
        pname = "configma";
        version = (pkgs.lib.importTOML ./configma-rs/Cargo.toml).package.version;
        src = pkgs.lib.cleanSource ./configma-rs;
        cargoLock.lockFile = ./configma-rs/Cargo.lock;
        buildInputs = with pkgs; [fzf];
      };

      configma = pkgs.stdenv.mkDerivation (finalAttrs: {
        pname = "configma";
        version = "0.2.0";
        src = pkgs.lib.cleanSource ./.;
        dontUnpack = true;

        nativeBuildInputs = [pkgs.zig];

        # zig fetches zhottem (and its transitive deps) in this fixed-output
        # derivation; the main build then runs offline against the result.
        zigDeps = pkgs.zig_0_17.fetchDeps {
          inherit (finalAttrs) pname version src;
          fetchAll = true;
          hash = "sha256-eDzipIW9UxchfMV+JgjnQdZP2nBwsWW9JtIntYyvWVM=";
        };

        buildPhase = ''
          export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global-cache
          export ZIG_LOCAL_CACHE_DIR=$TMPDIR/zig-local-cache
          mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
          ln -s ${finalAttrs.zigDeps} "$ZIG_GLOBAL_CACHE_DIR/p"

          cp -r "$src" "$TMPDIR/configma"
          chmod -R u+w "$TMPDIR/configma"

          cd "$TMPDIR/configma"
          zig build \
            -Doptimize=ReleaseSafe \
            -Dtarget=${system}-${if pkgs.stdenv.hostPlatform.isMusl then "musl" else "gnu"} \
            --prefix "$out"
        '';

        dontInstall = true;
      });
    in {
      packages = {
        configma-rs = configma-rs;
        configma = configma;
        default = configma;
      };


      devShells.default = pkgs.mkShell {
        nativeBuildInputs = env-packages pkgs;
      };
    });
}
