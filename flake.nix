{
  description = "phonetpm: phone as a biometric ssh-agent / age backend";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    crane.url = "github:ipetkov/crane";
  };

  outputs = { self, nixpkgs, rust-overlay, crane }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ rust-overlay.overlays.default ];
        config = {
          allowUnfree = true;
          android_sdk.accept_license = true;
        };
      };
      ndkVersion = "27.2.12479018";
      buildTools = "35.0.0";
      android = pkgs.androidenv.composeAndroidPackages {
        platformVersions = [ "35" ];
        buildToolsVersions = [ buildTools ];
        includeNDK = true;
        ndkVersions = [ ndkVersion ];
        includeEmulator = false;
        includeSystemImages = false;
      };
      sdk = "${android.androidsdk}/libexec/android-sdk";
      src = nixpkgs.lib.fileset.toSource {
        root = ./.;
        fileset = nixpkgs.lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./crates ];
      };
      rust = pkgs.rust-bin.stable.latest.default.override {
        extensions = [ "rust-src" "rust-analyzer" ];
        targets = [ "aarch64-linux-android" "x86_64-linux-android" ];
      };
      hostSystems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      darwinPkgs = import nixpkgs { system = "aarch64-darwin"; overlays = [ rust-overlay.overlays.default ]; };
      # Host binaries (`phonetpm`, `age-plugin-phone`); the Android app is built in the devShell.
      # Built with crane so that a source change does not rebuild the dependencies.
      phonetpm = pkgs: (crane.mkLib pkgs).buildPackage {
        pname = "phonetpm";
        inherit src;
        # The tests build a reqwest client, which needs CA certificates.
        nativeCheckInputs = [ pkgs.cacert ];
        cargoExtraArgs = "--locked -p phonetpm";
        # Skip crane's extra `cargo check` of the dependencies.
        cargoCheckCommand = "true";
        # The macOS build sandbox does not allow binding sockets.
        # So the phone library, whose tests all do, is tested on Linux only.
        cargoTestExtraArgs = if !pkgs.stdenv.hostPlatform.isDarwin then "-p phonetpm-mobile" else "-- --skip=link_negotiates_x25519mlkem768 --skip=only_tap_endpoints_get_a_notification --skip=with_phone::";
        meta = {
          description = "phone as a biometric ssh-agent / age backend (host side)";
          license = pkgs.lib.licenses.mit;
          mainProgram = "phonetpm";
          platforms = hostSystems;
        };
      };
      # The libraries of the Android app. uniffi-bindgen reads the static one,
      # as stripping removes its metadata from the shared ones.
      android-libs = ((crane.mkLib pkgs).overrideToolchain rust).buildPackage {
        pname = "phonetpm-android-libs";
        inherit src;
        nativeBuildInputs = [ pkgs.cargo-ndk ];
        ANDROID_NDK_HOME = "${sdk}/ndk/${ndkVersion}";
        buildPhaseCargoCommand = "cargo ndk -t arm64-v8a -t x86_64 build --locked --release -p phonetpm-mobile --lib";
        doCheck = false;
        doNotPostBuildInstallCargoBinaries = true;
        installPhaseCommand = ''
          install -D -t $out/jniLibs/arm64-v8a target/aarch64-linux-android/release/libphonetpm_mobile.so
          install -D -t $out/jniLibs/x86_64 target/x86_64-linux-android/release/libphonetpm_mobile.so
          install -D -t $out/lib target/aarch64-linux-android/release/libphonetpm_mobile.a
        '';
        # strip and patchelf are for host binaries.
        dontFixup = true;
      };

      # crane for the iOS libraries: rust-overlay's minimal
      # toolchain (no docs, clippy or rustfmt to download and cache) with the
      # given targets, the vendored dependencies and uniffi-bindgen.
      mobileCrane = pkgs: targets:
        let
          craneLib = ((crane.mkLib pkgs).overrideToolchain (p: p.rust-bin.stable.latest.minimal.override {
            inherit targets;
          })).overrideScope (final: prev: {
            # crane's helper, crane-utils, is built with nixpkgs' rustc and
            # cargo by default. Build it with this toolchain, so the builds
            # need no second Rust toolchain.
            craneUtils = prev.craneUtils.override {
              rustPlatform = pkgs.makeRustPlatform { inherit (final) cargo rustc; };
            };
          });
          version = (builtins.fromTOML (builtins.readFile ./Cargo.toml)).workspace.package.version;
          src = craneLib.cleanCargoSource ./.;
          # askama_derive resolves symlinks in askama.toml's path but not in the
          # path of the file that includes it, so the relative path it computes
          # breaks through crane's per-crate vendor symlinks (uniffi_bindgen's
          # templates). Keep the path as given.
          cargoVendorDir = craneLib.vendorCargoDeps {
            inherit src;
            overrideVendorCargoPackage = p: drv:
              if p.name == "askama_derive" then
                drv.overrideAttrs (old: {
                  postPatch = (old.postPatch or "") + ''
                    substituteInPlace src/config.rs \
                      --replace-fail 'Ok((content, filename.canonicalize().ok()))' \
                                     'Ok((content, Some(filename)))'
                  '';
                })
              else drv;
          };
        in
        {
          inherit craneLib src cargoVendorDir version;
          uniffi-bindgen = craneLib.buildPackage {
            inherit src cargoVendorDir version;
            pname = "uniffi-bindgen";
            strictDeps = true;
            cargoExtraArgs = "--locked -p uniffi-bindgen";
            doCheck = false;
          };
        };

      # iOS static libraries built with crane: each target's dependencies are a
      # derivation of their own, so they are only rebuilt when Cargo.lock or
      # the toolchain changes. Impure: C code and links for iOS need Xcode's
      # clang and SDKs from /Applications, so these need the build sandbox off
      # or relaxed (__noChroot).
      iosPackages =
        let
          inherit (mobileCrane darwinPkgs [ "aarch64-apple-ios" "aarch64-apple-ios-sim" ])
            craneLib src cargoVendorDir version uniffi-bindgen;
          lib = darwinPkgs.lib;
          iosLib = target:
            let
              v = lib.replaceStrings [ "-" ] [ "_" ] target;
              args = {
                inherit src cargoVendorDir version;
                pname = "phonetpm-mobile-${target}";
                strictDeps = true;
                cargoExtraArgs = "--locked -p phonetpm-mobile --lib";
                CARGO_BUILD_TARGET = target;
                doCheck = false;
                # Skip crane's extra `cargo check` pass over the dependencies.
                cargoCheckCommand = "true";
                __noChroot = true;
                preBuild = ''
                  # nixpkgs' macOS SDK and wrapped clang cannot build for iOS.
                  unset SDKROOT DEVELOPER_DIR
                  # Xcode's tools expect a writable home.
                  export HOME=$TMPDIR
                  # cc-rs runs `xcrun` from PATH; shadow the xcbuild one that
                  # nixpkgs' SDK provides, which knows no iOS SDKs.
                  mkdir -p $TMPDIR/xcode-bin
                  ln -sf /usr/bin/xcrun $TMPDIR/xcode-bin/xcrun
                  export PATH=$TMPDIR/xcode-bin:$PATH
                  export IPHONEOS_DEPLOYMENT_TARGET=16.0
                  export CC_${v}=$(/usr/bin/xcrun -f clang)
                  export AR_${v}=$(/usr/bin/xcrun -f ar)
                  export CARGO_TARGET_${lib.toUpper v}_LINKER=$CC_${v}
                '';
              };
              deps = craneLib.buildDepsOnly args;
            in
            {
              inherit deps;
              a = craneLib.buildPackage (args // {
                cargoArtifacts = deps;
                installPhaseCommand = ''
                  install -Dm644 target/${target}/release/libphonetpm_mobile.a -t $out/lib
                '';
              });
            };
          device = iosLib "aarch64-apple-ios";
          sim = iosLib "aarch64-apple-ios-sim";
        in
        {
          inherit uniffi-bindgen;
          ios-deps-device = device.deps;
          ios-lib-device = device.a;
          ios-deps-sim = sim.deps;
          ios-lib-sim = sim.a;
          # Swift bindings, header and module map, from the metadata in the
          # device library. uniffi-bindgen runs `cargo metadata` in the
          # workspace; --metadata-no-deps keeps that offline.
          ios-bindings = darwinPkgs.runCommand "phonetpm-ios-bindings-${version}" {
            nativeBuildInputs = [ uniffi-bindgen craneLib.cargo ];
          } ''
            export HOME=$TMPDIR
            cd ${src}
            uniffi-bindgen generate --metadata-no-deps --no-format --language swift \
              --out-dir $out ${device.a}/lib/libphonetpm_mobile.a
          '';
        };
    in
    {
      packages = nixpkgs.lib.genAttrs hostSystems (s: {
        default = phonetpm nixpkgs.legacyPackages.${s};
      } // nixpkgs.lib.optionalAttrs (s == system) { inherit android-libs; }
        // nixpkgs.lib.optionalAttrs (s == "aarch64-darwin") iosPackages);

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          rust
          pkgs.cargo-ndk
          pkgs.jdk17
          pkgs.gradle
          android.androidsdk
          pkgs.pkg-config
          pkgs.age
          pkgs.openssh
        ];
        ANDROID_HOME = sdk;
        ANDROID_SDK_ROOT = sdk;
        ANDROID_NDK_HOME = "${sdk}/ndk/${ndkVersion}";
        JAVA_HOME = pkgs.jdk17;
        GRADLE_OPTS = "-Dorg.gradle.project.android.aapt2FromMavenOverride=${sdk}/build-tools/${buildTools}/aapt2";
      };

      # iOS: mkShellNoCC keeps nixpkgs' compiler and macOS SDK out, so cargo
      # and xcodebuild use Xcode's toolchain and iOS SDKs.
      devShells.aarch64-darwin.default = darwinPkgs.mkShellNoCC {
        packages = [
          (darwinPkgs.rust-bin.stable.latest.default.override {
            extensions = [ "rust-src" "rust-analyzer" ];
            targets = [ "aarch64-apple-ios" "aarch64-apple-ios-sim" "x86_64-apple-ios" ];
          })
          darwinPkgs.xcodegen
        ];
      };
    };
}
