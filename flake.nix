{
  description = "Package oh-my-pi from source and upstream binaries";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    bun2nix = {
      url = "github:nix-community/bun2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-bun = {
      url = "github:ryoppippi/nix-bun";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      bun2nix,
      nix-bun,
      rust-overlay,
      # `self` is always passed; this flake has no use for it.
      ...
    }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;

      pname = "oh-my-pi";
      binData = builtins.fromJSON (builtins.readFile ./bin-hashes.json);

      # Everything evaluation needs to know about the upstream release lives in
      # this repository: `hashes.json` holds the scalars and the release
      # tarball's hash, `upstream/` holds verbatim copies of the files the
      # derivation parses. Reading any of it out of the tarball instead — the
      # way a `flake = false` source input invites — would make every
      # evaluation, `nix profile add` included, download 44 MiB from GitHub
      # before Nix could even name the derivation, let alone substitute it from
      # the binary cache.
      #
      # Pinned by commit, not by tag: upstream force-moves release tags onto new
      # commits. `scripts/update.py` resolves the tag with `git ls-remote`,
      # records the commit it saw, and rewrites the pin and `upstream/` with it.
      srcData = builtins.fromJSON (builtins.readFile ./hashes.json);
      sourceVersion = srcData.version;

      # One Bun release runs the build and is embedded in the binary, so the pin
      # must clear both floors upstream declares: `engines.bun`, which `cli.ts`
      # enforces at startup for its unguarded `Bun.Image` calls, and the root
      # `packageManager`; both read >=1.4.4 as of 19.0.0. Both halves of that
      # floor are load bearing. The minor: `bytecode: true` in
      # `compile-binary.ts` switches Bun's output format to CommonJS, and only
      # 1.4 lowers this graph's `import.meta.resolve` out of that program
      # wrapper; 1.3.x emits no bytecode and dies before `main` with
      # `TypeError: Expected CommonJS module to have a function wrapper`. The
      # patch: 18.13.0 raised the floor from 1.4 because 1.4.3 and older still
      # trust the compromised eMudhra CAs (CVE-2026-91403) and carry a Brotli
      # decoder out-of-bounds write (CVE-2026-111497). nixpkgs' bun (1.4.2)
      # predates both fixes, hence nix-bun; `scripts/update.py` rechecks the
      # pin on every update.
      requiredBunVersion = srcData.bunVersion;
      bunSourcesFile = nix-bun + "/versions/${requiredBunVersion}.json";

      pkgs = import nixpkgs {
        inherit system;
        overlays = [
          rust-overlay.overlays.default
          bun2nix.overlays.default
          (final: _previous: {
            bun =
              if builtins.pathExists bunSourcesFile then
                final.callPackage (nix-bun + "/package.nix") { sourcesFile = bunSourcesFile; }
              else
                throw "nix-bun packages no Bun ${requiredBunVersion}; update the nix-bun input";
          })
        ];
      };

      # A fixed-output fetch rather than a flake input: the store path follows
      # from `hashes.json` alone, so nothing is downloaded until something
      # actually builds from source.
      sourceSrc = pkgs.fetchzip {
        name = "${pname}-${sourceVersion}-source";
        url = "https://github.com/can1357/oh-my-pi/archive/${srcData.rev}.tar.gz";
        hash = srcData.hash;
      };

      # The updater vendors the complete manifest for the release named in the
      # registry header, not its individual declarations. Evaluation stays offline.
      # https://github.com/stencil-hq/wasm-grammars/releases/tag/v1
      # https://github.com/stencil-hq/wasm-grammars/releases/download/v1/manifest.json
      grammarManifest = builtins.fromJSON (builtins.readFile ./grammars.json);
      grammarFiles = map (
        grammar:
        pkgs.fetchurl {
          name = grammar.file;
          url = "https://github.com/stencil-hq/wasm-grammars/releases/download/${grammarManifest.release}/${grammar.file}.zst";
          sha256 = grammar.sha256;
          downloadToTemp = true;
          postFetch = ''
            ${pkgs.zstd}/bin/zstd --decompress --stdout "$downloadedFile" > "$out"
          '';
        }
      ) grammarManifest.grammars;
      grammars = pkgs.stdenvNoCC.mkDerivation {
        pname = "${pname}-grammars";
        version = grammarManifest.release;
        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out"
          ${lib.concatMapStringsSep "\n" (file: ''
            install -m644 ${file} "$out/${file.name}"
          '') grammarFiles}
          runHook postInstall
        '';
      };

      # `--smoke-test` starts a daemon broker whose runtime directory is a
      # `mkdtemp` straight under `os.tmpdir()` (upstream
      # `launch/client.ts:smokeTestDaemonBroker`), and every broker sweeps that
      # directory's *siblings*: 17.3.5's `pruneDeadDaemonRuntimeDirs` deletes
      # each neighbouring directory that has no live broker and has not been
      # touched for five minutes. Rooted at the builder's `TMPDIR` that sweep
      # reaches `$NIX_BUILD_TOP/source` — this phase's own working directory —
      # once the build outlives the grace period, and the next worker thread
      # then dies in `getcwd` with `CurrentWorkingDirectoryUnlinked`. Give omp a
      # private, freshly created tmpdir so the sweep only ever sees scratch
      # directories the check itself just made.
      installCheckEnvironment = ''
        export HOME="$TMPDIR/check-home"
        export XDG_DATA_HOME="$TMPDIR/check-xdg-data"
        export TMPDIR="$TMPDIR/check-tmp"
        export TMP="$TMPDIR" TEMP="$TMPDIR" TEMPDIR="$TMPDIR"
        mkdir -p "$HOME" "$XDG_DATA_HOME/omp" "$TMPDIR"
      '';
      installShellCompletions = ''
        completion_dir="$TMPDIR/completions"
        completion_runtime_dir="$TMPDIR/completion-runtime"
        rm -rf "$completion_dir" "$completion_runtime_dir"
        mkdir -p "$completion_dir" "$completion_runtime_dir/home" "$completion_runtime_dir/xdg"

        HOME="$completion_runtime_dir/home" XDG_DATA_HOME="$completion_runtime_dir/xdg" \
          "$out/bin/omp" completions bash > "$completion_dir/omp.bash"
        HOME="$completion_runtime_dir/home" XDG_DATA_HOME="$completion_runtime_dir/xdg" \
          "$out/bin/omp" completions zsh > "$completion_dir/_omp"
        HOME="$completion_runtime_dir/home" XDG_DATA_HOME="$completion_runtime_dir/xdg" \
          "$out/bin/omp" completions fish > "$completion_dir/omp.fish"

        installShellCompletion --bash --name omp "$completion_dir/omp.bash"
        installShellCompletion --zsh --name _omp "$completion_dir/_omp"
        installShellCompletion --fish --name omp.fish "$completion_dir/omp.fish"
      '';
      installCheckCompletions = ''
        test -s "$out/share/bash-completion/completions/omp"
        test -s "$out/share/zsh/site-functions/_omp"
        test -s "$out/share/fish/vendor_completions.d/omp.fish"
      '';
      # The addon dlopens these by bare name, so nothing links them and
      # autoPatchelf cannot discover them: `pi-voice` drives `/live` capture
      # with PulseAudio and falls back to ALSA, and Wayland screen capture
      # loads `libpipewire-0.3.so.0` on first use.
      dlopenedLibraries = [
        pkgs.libpulseaudio
        pkgs.alsa-lib
        pkgs.pipewire
      ];
      useLooseNativeAddons = ''
        # Nix ships native addons as loose .node files next to the compiled
        # executable. Disable embedding through the compiler's native option so
        # the binary does not carry a compressed native archive that every new
        # version would unpack into ~/.omp/natives on first start; the loader
        # falls back to loose files from process.execPath's directory.
        substituteInPlace packages/coding-agent/scripts/build-binary.ts \
          --replace-fail 'native: crossBuild ?? { platform: process.platform, arch: process.arch },' \
            'native: null,'
      '';
      commonMeta = {
        description = "AI coding agent for the terminal";
        homepage = "https://github.com/can1357/oh-my-pi";
        license = lib.licenses.mit;
        mainProgram = "omp";
        platforms = [ system ];
      };

      rustTarget = "x86_64-unknown-linux-gnu";
      # Upstream drives the shipping addons through Bazel since 17.1.6, but the
      # rule (upstream `bazel/defs.bzl`, `crates/natives/BUILD.bazel`) only
      # compiles the `pi_natives` cdylib at opt/thin-LTO/cgu=16/strip-symbols —
      # exactly the cargo `ci` profile — with an x86-64 `-Ctarget-cpu` floor,
      # then renames it to the loader's canonical filename. Cargo covers that, so
      # the build stays Bazel-free. The napi CLI is not needed either:
      # `packages/natives/native/index.{js,d.ts}` are committed and regenerated
      # only when the Rust API changes.
      #
      # Since 18.3.3 the crate links a blank `PI_NATIVES_VERSION_STAMP:` slot
      # that upstream's install step (`scripts/bazel-natives.ts`) fills with
      # `packages/natives/package.json#version` after linking. The loader
      # rejects an addon whose `__piNativesBuildVersion()` does not report that
      # version, so every addon cargo builds has to be stamped the same way.
      #
      # Upstream 25a1c0e (after 19.4.0) ships one x64 addon per platform instead
      # of the x86-64-v2 `-baseline` and x86-64-v3 `-modern` pair: hot paths
      # select AVX2 at runtime, and `-Ztune-cpu=generic` (upstream's
      # `_X64_RUSTC_FLAGS`) undoes the Sandy Bridge tuning the x86-64-v2 model
      # implies, which splits those 256-bit loads in half. Ship that addon now:
      # the variant-aware loader in 19.3.0 and 19.4.0
      # (`getAddonFilenames` in `packages/natives/native/loader-state.js`)
      # falls back to the unsuffixed `pi_natives.linux-x64.node` whichever
      # variant its AVX2 probe picks, and probes it beside `process.execPath`.
      nativeAddonRustFlags = "-C target-cpu=x86-64-v2 -Z tune-cpu=generic";
      nativeAddonFile = "pi_natives.linux-x64.node";
      # Keep strict aliasing disabled for locally compiled tree-sitter grammars:
      # vendored `array.h` headers type-pun `Array(T)*` through a generic `Array*`,
      # so GCC may retain a stale pointer across `_array__grow`'s realloc.
      # Fixed in tree-sitter 0.26.4 (tree-sitter/tree-sitter@ed6e42c), but grammar
      # crates vendor their headers independently of the runtime.
      # Haskell, which exposed this with GCC 16, now ships as prebuilt WASM and
      # is no longer compiled by this wrapper.
      #
      # cc-rs spawns the compiler from each crate's build script, so
      # `CARGO_PKG_NAME` selects which crates get the flag.
      treeSitterCc = pkgs.writeShellScript "cc-tree-sitter" ''
        case ''${CARGO_PKG_NAME-} in
        *tree-sitter*) set -- "$@" -fno-strict-aliasing ;;
        esac
        exec ${pkgs.stdenv.cc}/bin/cc "$@"
      '';

      # Upstream pins a nightly in `rust-toolchain.toml` for pi-natives'
      # `#![feature(alloc_error_hook)]` and for cargo's `[unstable]
      # embed-metadata` in `.cargo/config.toml`, and sets
      # `workspace.package.rust-version` to that nightly's version (`1.101`
      # since 18.17.0, inherited by `omp-shell`). Build with the newest stable
      # release instead, so the toolchain only moves with this flake's
      # rust-overlay input rather than with every pin bump upstream:
      # `RUSTC_BOOTSTRAP` unlocks the rustc feature and `--ignore-rust-version`
      # bypasses the nightly MSRV check. `embed-metadata` only trims `target/`;
      # a cargo that predates the key warns about it and carries on. Library
      # APIs that only the nightly marks `const` cannot be unlocked that way:
      # `postPatch` below drops `const` from the few callers that need them.
      #
      # Since 19.3.0 that config also sets `trim-paths = "all"` on the `dev`
      # and `release` profiles (`ci` inherits the latter). Cargo stabilised the
      # key in 1.101, which upstream's nightly already is; cargo 1.100 refuses
      # to build with it unless `-Ztrim-paths` opts in, which `RUSTC_BOOTSTRAP`
      # permits on stable. Drop the flag once the stable toolchain reaches 1.101.
      rustToolchain = pkgs.rust-bin.stable.latest.minimal;
      rustPlatform = pkgs.makeRustPlatform {
        cargo = rustToolchain;
        rustc = rustToolchain;
      };

      # `importCargoLock` runs `cargo metadata` on the workspace root of every
      # git dependency, in derivations the addon's `RUSTC_BOOTSTRAP` does not
      # reach. Tern's root manifest enables the unstable `profile-rustflags`
      # feature, which a stable cargo refuses to parse without it.
      importCargoLock = rustPlatform.importCargoLock.override {
        cargo = pkgs.writeShellScriptBin "cargo" ''
          RUSTC_BOOTSTRAP=1 exec ${rustToolchain}/bin/cargo "$@"
        '';
      };

      # A derivation of its own, so the addon survives changes to the JS build
      # untouched.
      nativeAddon = pkgs.stdenv.mkDerivation {
        pname = "${pname}-natives";
        version = sourceVersion;
        src = sourceSrc;

        patches = [
          (pkgs.replaceVars ./system-grammars.patch {
            inherit grammars;
          })
        ];
        # `omp-shell`'s `Vproc` liveness checks are `const fn`s calling
        # `VecDeque::is_empty`, which is `const` only on nightly: `has_work`
        # since 18.18.3, and since 19.6.0 also `has_code`, which `has_work` now
        # calls. Every caller is runtime code, so a plain `fn` is equivalent.
        postPatch = ''
          substituteInPlace crates/shell/src/bash/vm/proc.rs \
            --replace-fail 'pub const fn has_code(' 'pub fn has_code(' \
            --replace-fail 'pub const fn has_work(' 'pub fn has_work('
        '';

        cargoDeps = importCargoLock {
          lockFile = ./upstream/Cargo.lock;
          # Recorded by `scripts/update.py`, one per git commit in the lockfile.
          # `allowBuiltinFetchGit` would need none, but clones during evaluation.
          outputHashes = srcData.cargoOutputHashes;
        };

        nativeBuildInputs = [
          # `opusic-sys` — the `-sys` layer under the `opus` crate — has no
          # system-libopus path: its default `bundled` feature always compiles
          # and statically links the libopus it vendors, with CMake.
          pkgs.cmake
          # Upstream's `.cargo/config.toml` pins `CMAKE_GENERATOR=Ninja` for the
          # whole workspace, so every cmake-rs build script configures with `-G
          # Ninja` and dies unless that generator's build program is on PATH.
          pkgs.ninja
          pkgs.pkg-config
          pkgs.removeReferencesTo
          pkgs.writableTmpDirAsHomeHook
          rustToolchain
          rustPlatform.cargoSetupHook
        ];
        strictDeps = true;
        dontConfigure = true;
        # CMake belongs to `opusic-sys`, not this derivation's source root.
        dontUseCmakeConfigure = true;
        # The `ci` profile strips symbols already.
        dontStrip = true;

        env = {
          RUSTC_BOOTSTRAP = "1";
          # pcre2-sys links a pkg-config libpcre2 when it finds one; upstream
          # release builds force the vendored static build instead.
          PCRE2_SYS_STATIC = "1";
        };

        buildPhase = ''
          runHook preBuild

          CC=${treeSitterCc} RUSTFLAGS="${nativeAddonRustFlags}" \
            cargo build --offline --profile ci --package omp-natives \
              --ignore-rust-version \
              -Ztrim-paths \
              --target ${rustTarget}

          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall

          install -Dm755 "target/${rustTarget}/ci/libpi_natives.so" \
            "$out/lib/${nativeAddonFile}"
          # The linker's RPATH names this output, and the fixup that shrinks
          # it leaves the old string behind: the oh-my-pi build that copies
          # the addon would otherwise keep this whole output alive.
          remove-references-to -t "$out" "$out/lib/${nativeAddonFile}"

          runHook postInstall
        '';
      };

      # `fetchBunDeps` hands the file to `pkgs.callPackage`, whose autofill
      # supplies `copyPathToStore` — an eval-time `builtins.path`. Upstream
      # applies it to every workspace member through a path relative to
      # `bun.nix` itself (`copyPathToStore ../packages/agent`), and the verbatim
      # copy keeps that spelling, so those literals land beside `upstream/`,
      # where nothing exists. Redirect them into the fetched tree, and copy in a
      # derivation: an eval-time copy would realise `sourceSrc`, downloading the
      # tarball during evaluation.
      #
      # The root comes from `bunNixFile` itself, through `toString`. Anything
      # else drifts: interpolating a directory (`"${./.}"`) copies the whole
      # working tree into the store a second time, under a path that no longer
      # prefixes the literals it is meant to strip.
      bunNixFile = ./upstream/bun.nix;
      bunNixRoot = dirOf (dirOf (toString bunNixFile));
      bunWorkspaceMember =
        path:
        let
          relative = lib.removePrefix "${bunNixRoot}/" (toString path);
        in
        if lib.hasPrefix "/" relative then
          throw "upstream/bun.nix reads ${toString path}, which is outside ${bunNixRoot}"
        else
          pkgs.runCommandLocal "bun-workspace-${baseNameOf relative}" { } ''
            cp -r "${sourceSrc}/${relative}" "$out"
          '';
      bunNix =
        args:
        import bunNixFile (
          {
            inherit (pkgs) fetchFromGitHub fetchgit fetchurl;
            copyPathToStore = bunWorkspaceMember;
          }
          // args
        );

      bunDeps = pkgs.bun2nix.fetchBunDeps {
        inherit bunNix;
        overrides = pkgs.bun2nix.patchedDependenciesToOverrides {
          # Applying a patch copies it into the store during evaluation, so
          # these have to be repository files as well.
          patchedDependencies = lib.mapAttrs (_: patch: ./upstream + "/${patch}") srcData.patchedDependencies;
        };
      };

      ohMyPi = pkgs.stdenv.mkDerivation {
        inherit pname bunDeps;
        version = sourceVersion;
        src = sourceSrc;

        nativeBuildInputs = [
          pkgs.autoPatchelfHook
          pkgs.bun
          pkgs.bun2nix.hook
          pkgs.installShellFiles
          pkgs.writableTmpDirAsHomeHook
        ];

        buildInputs = [
          pkgs.stdenv.cc.cc.lib
          pkgs.zlib
        ];
        strictDeps = true;
        dontConfigure = true;
        dontStrip = true;
        # Nix builders cannot hardlink cache files into node_modules.
        bunInstallFlags = [
          "--linker=isolated"
          "--backend=copyfile"
        ];
        dontRunLifecycleScripts = true;
        # Bun preserves shebangs in the compiled entrypoint and, with splitting,
        # lazy chunks such as omp-stats. bun2nix's patchShebangs would inject a
        # build-time Bun store reference into each. Build scripts run through
        # `bun` explicitly, so leave source shebangs untouched. Do not scrub the
        # finished payload: changing embedded source invalidates JSC bytecode.
        dontUseBunPatch = true;

        postPatch = useLooseNativeAddons;

        buildPhase = ''
          runHook preBuild

          export HOME="$TMPDIR/home"
          export XDG_CACHE_HOME="$TMPDIR/xdg-cache"
          mkdir -p "$HOME" "$XDG_CACHE_HOME"
          export LD_LIBRARY_PATH="${lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib ]}"

          # The stamp script runs on Bun inside the JS workspace, so the addon
          # is stamped where oh-my-pi stages it rather than by its own build.
          install -Dm755 "${nativeAddon}/lib/${nativeAddonFile}" \
            "packages/natives/native/${nativeAddonFile}"
          bun scripts/stamp-native-version.ts "packages/natives/native/${nativeAddonFile}"

          bun --cwd=packages/coding-agent run build

          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall

          install -Dm755 packages/coding-agent/dist/omp "$out/lib/omp/omp"
          install -Dm755 "packages/natives/native/${nativeAddonFile}" \
            "$out/lib/omp/${nativeAddonFile}"
          install -d "$out/bin"
          # A symlink, not a wrapper: process.execPath resolves through it to
          # the real binary, so the loader still finds the loose addon beside
          # it, and no LD_LIBRARY_PATH leaks into everything omp spawns.
          ln -s ../lib/omp/omp "$out/bin/omp"
          install -Dm644 LICENSE "$out/share/licenses/${pname}/LICENSE"

          runHook postInstall
        '';

        preFixup = ''
          ohMyPiPostFixup() {
            patchelf --add-rpath "${lib.makeLibraryPath dlopenedLibraries}" \
              "$out/lib/omp/${nativeAddonFile}"
            ${installShellCompletions}
          }
          postFixupHooks+=(ohMyPiPostFixup)
        '';
        # The standalone executable must not retain the build-time Bun. The
        # addon is a copy; a reference to its build would ship it twice.
        disallowedReferences = [
          pkgs.bun
          nativeAddon
        ];

        doInstallCheck = true;
        installCheckPhase = ''
          runHook preInstallCheck

          ${installCheckEnvironment}
          smoke_output=$("$out/bin/omp" --smoke-test)
          if [ "$smoke_output" != "smoke-test: ok" ]; then
            echo "unexpected smoke test output: $smoke_output"
            exit 1
          fi

          bun_runtime=$(BUN_BE_BUN=1 "$out/bin/omp" \
            -e 'console.log(`''${Bun.version} ''${typeof Bun.Image}`)')
          if [ "$bun_runtime" != "${requiredBunVersion} function" ]; then
            echo "unexpected embedded Bun runtime: $bun_runtime"
            exit 1
          fi

          # Bytecode costs +52 MiB and pays for it only while JSC accepts it:
          # `--version` on 18.2.2 takes 67 ms on a hit and 499 ms on a miss, and
          # a miss still starts. JSC reports the verdict on stderr.
          if ! BUN_JSC_verboseDiskCache=1 "$out/bin/omp" --version 2>&1 >/dev/null |
            grep -q 'Cache hit for sourceCode'; then
            echo "startup rejected the embedded JSC bytecode"
            exit 1
          fi

          ${installCheckCompletions}

          test -x "$out/lib/omp/${nativeAddonFile}"
          if [ -e "$XDG_DATA_HOME/omp/natives" ] || [ -e "$HOME/.omp/natives" ]; then
            echo "omp wrote native addons to a user cache"
            exit 1
          fi

          runHook postInstallCheck
        '';

        passthru = {
          inherit bunDeps nativeAddon rustToolchain;
          bun = pkgs.bun;
        };

        meta = commonMeta;
      };

      binVersion = binData.version;
      binAssetNames = {
        x86_64-linux = "omp-linux-x64";
      };
      binAssetName = binAssetNames.${system} or (throw "oh-my-pi-bin is not packaged for ${system}");
      binHash = binData.hashes.${system} or (throw "missing oh-my-pi-bin hash for ${system}");
      binSrc = pkgs.fetchurl {
        url = "https://github.com/can1357/oh-my-pi/releases/download/v${binVersion}/${binAssetName}";
        hash = binHash;
      };

      ohMyPiBin = pkgs.stdenv.mkDerivation {
        pname = "${pname}-bin";
        version = binVersion;
        src = binSrc;

        nativeBuildInputs = [
          pkgs.autoPatchelfHook
          pkgs.makeWrapper
          pkgs.installShellFiles
        ];
        buildInputs = [
          pkgs.stdenv.cc.cc.lib
          pkgs.zlib
        ];
        strictDeps = true;
        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;
        dontStrip = true;

        installPhase = ''
          runHook preInstall

          install -Dm755 "$src" "$out/lib/omp/omp"
          # Release binaries embed a compressed addon that is unpacked into
          # ~/.omp/natives at first start, so its dlopen()s cannot be resolved
          # with patchelf the way the source build does it; the loader path has
          # to provide them instead.
          makeWrapper "$out/lib/omp/omp" "$out/bin/omp" \
            --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath dlopenedLibraries}"

          runHook postInstall
        '';

        preFixup = ''
          installShellCompletionsHook() {
            ${installShellCompletions}
          }
          postFixupHooks+=(installShellCompletionsHook)
        '';

        doInstallCheck = true;
        installCheckPhase = ''
          runHook preInstallCheck

          ${installCheckEnvironment}
          smoke_output=$("$out/bin/omp" --smoke-test)
          if [ "$smoke_output" != "smoke-test: ok" ]; then
            echo "unexpected smoke test output: $smoke_output"
            exit 1
          fi

          ${installCheckCompletions}

          runHook postInstallCheck
        '';

        meta = commonMeta;
      };
    in
    {
      formatter.${system} = pkgs.nixfmt;

      packages.${system} = {
        default = ohMyPi;
        "oh-my-pi" = ohMyPi;
        "oh-my-pi-bin" = ohMyPiBin;
        "oh-my-pi-grammars" = grammars;
      };

      apps.${system} = {
        default = {
          type = "app";
          program = "${ohMyPi}/bin/omp";
        };
        "oh-my-pi" = {
          type = "app";
          program = "${ohMyPi}/bin/omp";
        };
        "oh-my-pi-bin" = {
          type = "app";
          program = "${ohMyPiBin}/bin/omp";
        };
      };
    };
}
