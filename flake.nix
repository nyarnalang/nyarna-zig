{
  inputs = {
    zicross.url = "github:flyx/Zicross";
    nixpkgs.follows = "zicross/nixpkgs";
    utils.url = "github:numtide/flake-utils";
    filter.url = "github:numtide/nix-filter";
    # Rust toolchain with the wasm32-wasip2 target for the Zed extension
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
  outputs = { self, zicross, utils, filter, nixpkgs, rust-overlay }:
    with utils.lib;
    eachSystem allSystems (system:
      let
        # edit these when releasing
        version_base = "0.1.0";
        release = false;

        pkgs = import nixpkgs {
          inherit system;
          overlays = [
            zicross.overlays.zig
            rust-overlay.overlays.default
            zicross.overlays.debian
            zicross.overlays.windows
          ];
        };
        version = if release then
          version_base
        else
          "${version_base}-${self.shortRev or self.lastModifiedDate}";

        # hash of the dependencies in build.zig.zon (zig-clap, lsp-kit).
        # set to "" and build to get the new hash after changing them.
        zigDepsHash = "sha256-0ZtGt5SnURV6JltdQqm7ieRTwHCOETNeqiTYs8eM0A0=";

        buildNyarna = { pname, src, ... }@args:
          pkgs.buildZig ({
            inherit version zigDepsHash;
            zigBuildFlags = [ "-Dversion=${version}" ];
            # the stdlib path is compiled into the CLI if it is absolute.
            # otherwise, the CLI searches the stdlib relative to its own
            # executable (this is the case for Windows packages).
            postConfigure = ''
              if [[ "$targetSharePath" = /* ]]; then
                zigFlags+=("-Dstdlib_path=$targetSharePath/lib")
              fi
            '';
          } // args);

        nyarna_cli = buildNyarna {
          pname = "nyarna";
          src = filter.lib.filter {
            root = ./.;
            exclude = [
              ./flake.nix ./flake.lock ./src/nyarna.js ./editor-support
            ];
          };
          doCheck = true;
        };

        nyarna_wasm = (buildNyarna {
          pname = "nyarna-wasm";
          src = filter.lib.filter {
            root = ./.;
            exclude = [ ./flake.nix ./flake.lock ./editor-support ];
          };
          zigBuildFlags = [ "-Dversion=${version}" "wasm" ];
          doCheck = false;
        }).overrideAttrs (_: {
          installPhase = ''
            runHook preInstall
            mkdir -p $out/www
            cp zig-out/lib/wasm.wasm $out/www/nyarna.wasm
            cp src/nyarna.js $out/www/nyarna.js
            runHook postInstall
          '';
        });

        # Zed extension, ready to be installed via "Install Dev Extension".
        # Contains the compiled extension.wasm but no Cargo.toml, so Zed
        # doesn't try to build anything in the read-only store path.
        zed_extension = let
          toolchain = pkgs.rust-bin.stable.latest.minimal.override {
            targets = [ "wasm32-wasip2" ];
          };
          rustPlatform = pkgs.makeRustPlatform {
            cargo = toolchain;
            rustc = toolchain;
          };
        in rustPlatform.buildRustPackage {
          pname = "nyarna-zed-extension";
          inherit version;
          src = ./editor-support/zed;
          cargoLock.lockFile = ./editor-support/zed/Cargo.lock;
          buildPhase = ''
            runHook preBuild
            cargo build --release --frozen --target wasm32-wasip2
            runHook postBuild
          '';
          doCheck = false;
          installPhase = ''
            runHook preInstall
            mkdir -p $out
            cp extension.toml $out/
            cp -r languages $out/
            cp target/wasm32-wasip2/release/zed_nyarna.wasm \
              $out/extension.wasm
            runHook postInstall
          '';
        };

        devShell = pkgs.mkShell {
          packages = [ pkgs.zig ];
          vscode_launch_json = builtins.toJSON {
            version = "0.2.0";
            configurations = builtins.map (kind: {
              name = "(lldb) ${kind}Test";
              type = "cppdbg";
              request = "launch";
              program = "\${workspaceFolder}/zig-out/bin/${kind}Test";
              args = [ ];
              cwd = "\${workspaceFolder}";
              externalConsole = false;
              MIMode = "lldb";
              environment = [{
                name = "NYARNA_STDLIB_PATH";
                value = "\${workspaceFolder}/lib";
              }];
            }) [ "lex" "parse" "interpret" "load" "output" ];
          };
          # test executables for debugging are created with
          # `zig build -Demit_bin=true`.
          shellHook = ''
            mkdir -p .vscode
            printenv vscode_launch_json >.vscode/launch.json
          '';
        };
      in {
        packages = rec {
          cli = nyarna_cli;
          cli_win64 = pkgs.packageForWindows nyarna_cli {
            targetSystem = "x86_64-windows";
          };
          wasm = nyarna_wasm;
          zed-extension = zed_extension;
          default = cli;
        };
        devShells.default = devShell;
      });
}
