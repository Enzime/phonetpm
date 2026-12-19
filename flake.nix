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
    in
    {
      packages = nixpkgs.lib.mapAttrs (_: h: { default = h.package; }) hostFor;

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
    };
}
