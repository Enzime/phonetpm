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
      rust = pkgs.rust-bin.stable.latest.default.override {
        extensions = [ "rust-src" "rust-analyzer" ];
        targets = [ "aarch64-linux-android" "x86_64-linux-android" ];
      };
      hostSystems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      darwinPkgs = import nixpkgs { system = "aarch64-darwin"; overlays = [ rust-overlay.overlays.default ]; };
      version = (builtins.fromTOML (builtins.readFile ./Cargo.toml)).workspace.package.version;
      # Host binaries (`phonetpm`, `age-plugin-phone`), with the dependencies
      # in a derivation of their own. The tests run in checks.<system>.host-tests
      # with the dev profile: the release profile's LTO links them for minutes.
      host = pkgs:
        let
          craneLib = crane.mkLib pkgs;
          args = {
            pname = "phonetpm";
            inherit version;
            src = craneLib.cleanCargoSource ./.;
            strictDeps = true;
            cargoExtraArgs = "--locked -p phonetpm";
            # Skip crane's extra `cargo check` pass over the dependencies.
            cargoCheckCommand = "true";
          };
          dev = args // { pname = "phonetpm-dev"; CARGO_PROFILE = "dev"; };
        in
        {
          package = craneLib.buildPackage (args // {
            cargoArtifacts = craneLib.buildDepsOnly (args // { doCheck = false; });
            doCheck = false;
            meta = {
              description = "phone as a biometric ssh-agent / age backend (host side)";
              license = pkgs.lib.licenses.mit;
              mainProgram = "phonetpm";
              platforms = hostSystems;
            };
          });
          tests = craneLib.cargoTest (dev // {
            cargoArtifacts = craneLib.buildDepsOnly dev;
            # The tests build reqwest clients, which load the system CA
            # certificates; the Linux build sandbox has none.
            nativeCheckInputs = [ pkgs.cacert ];
          });
        };
      hostFor = nixpkgs.lib.genAttrs hostSystems (s: host nixpkgs.legacyPackages.${s});

      # crane for the Android and iOS libraries: rust-overlay's minimal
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

      # Android shared libraries built with crane, like cargo-ndk would: each
      # ABI's dependencies are a derivation of their own, so they are only
      # rebuilt when Cargo.lock or the toolchain changes. Pure: the NDK comes
      # from the androidenv composition above.
      androidPackages =
        let
          inherit (mobileCrane pkgs [ "aarch64-linux-android" "x86_64-linux-android" ])
            craneLib src cargoVendorDir version uniffi-bindgen;
          lib = pkgs.lib;
          # android/app/build.gradle.kts's minSdk.
          minSdk = "31";
          ndk = "${android.ndk-bundle}/libexec/android-sdk/ndk/${ndkVersion}";
          ndkBin = "${ndk}/toolchains/llvm/prebuilt/linux-x86_64/bin";
          androidLib = abi: target: withBindings:
            let
              v = lib.replaceStrings [ "-" ] [ "_" ] target;
              V = lib.toUpper v;
              clang = "${ndkBin}/clang";
              clangTarget = "--target=${target}${minSdk}";
              # cargo-ndk's linker wrapper: the NDK's clang for the API level,
              # and 16 KiB pages, which NDK r27 does not default to.
              linker = pkgs.writeShellScript "${target}${minSdk}-linker" ''
                exec ${clang} ${clangTarget} -Wl,-z,max-page-size=16384 "$@"
              '';
              args = {
                inherit src cargoVendorDir version;
                pname = "phonetpm-mobile-${abi}";
                strictDeps = true;
                cargoExtraArgs = "--locked -p phonetpm-mobile --lib";
                CARGO_BUILD_TARGET = target;
                doCheck = false;
                # Skip crane's extra `cargo check` pass over the dependencies.
                cargoCheckCommand = "true";
                # aws-lc-sys may build with CMake.
                nativeBuildInputs = [ pkgs.cmake ];
                dontUseCmakeConfigure = true;
                # The variables cargo-ndk sets for the cc crate, CMake and cargo.
                "CC_${v}" = clang;
                "CFLAGS_${v}" = clangTarget;
                "CXX_${v}" = "${ndkBin}/clang++";
                "CXXFLAGS_${v}" = clangTarget;
                "AR_${v}" = "${ndkBin}/llvm-ar";
                "RANLIB_${v}" = "${ndkBin}/llvm-ranlib";
                "CARGO_TARGET_${V}_AR" = "${ndkBin}/llvm-ar";
                "CARGO_TARGET_${V}_LINKER" = linker;
                "BINDGEN_EXTRA_CLANG_ARGS_${v}" = "--sysroot=${ndk}/toolchains/llvm/prebuilt/linux-x86_64/sysroot";
                ANDROID_NDK_HOME = ndk;
                ANDROID_NDK_ROOT = ndk;
              };
              deps = craneLib.buildDepsOnly args;
            in
            {
              inherit deps;
              so = craneLib.buildPackage (args // {
                cargoArtifacts = deps;
                # Already stripped by cargo (the release profile), and the
                # host's strip does not know the target.
                dontStrip = true;
                installPhaseCommand = ''
                  install -Dm644 target/${target}/release/libphonetpm_mobile.so -t $out/lib
                '' + lib.optionalString withBindings ''
                  # Kotlin bindings, from the metadata in the staticlib: the
                  # stripped cdylib has none. uniffi-bindgen runs `cargo
                  # metadata` in the workspace; --metadata-no-deps keeps that
                  # offline.
                  uniffi-bindgen generate --metadata-no-deps --no-format --language kotlin \
                    --out-dir $kotlin target/${target}/release/libphonetpm_mobile.a
                '';
              } // lib.optionalAttrs withBindings {
                outputs = [ "out" "kotlin" ];
                nativeBuildInputs = args.nativeBuildInputs ++ [ uniffi-bindgen ];
              });
            };
          arm64 = androidLib "arm64-v8a" "aarch64-linux-android" true;
          x86_64 = androidLib "x86_64" "x86_64-linux-android" false;
        in
        {
          inherit uniffi-bindgen;
          android-deps-arm64 = arm64.deps;
          android-lib-arm64 = arm64.so;
          android-deps-x86_64 = x86_64.deps;
          android-lib-x86_64 = x86_64.so;
          # The layout of android/app/src/main/jniLibs.
          android-jnilibs = pkgs.runCommand "phonetpm-android-jnilibs-${version}" { } ''
            install -Dm644 ${arm64.so}/lib/libphonetpm_mobile.so -t $out/arm64-v8a
            install -Dm644 ${x86_64.so}/lib/libphonetpm_mobile.so -t $out/x86_64
          '';
          # android/app/src/main/java/uniffi, from the arm64 build.
          android-bindings = arm64.so.kotlin;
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
      packages = nixpkgs.lib.recursiveUpdate
        (nixpkgs.lib.mapAttrs (_: h: { default = h.package; }) hostFor)
        { x86_64-linux = androidPackages; aarch64-darwin = iosPackages; };

      checks = nixpkgs.lib.mapAttrs (_: h: { host-tests = h.tests; }) hostFor;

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
