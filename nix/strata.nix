# Strata for NixOS, without a container: the Terminal (`strata`) with the SYCL engines built here.
#
# The Terminal finds engines in one component folder that it also writes to (update state, settings beside it), so it
# cannot be the read-only store. The `strata` wrapper keeps the per-user folder (STRATA_COMPONENTS_DIR, by default
# $XDG_DATA_HOME/strata/components) and links the engines of this package into it at every start. A link to another Nix
# build (an older generation, perhaps garbage-collected) is replaced; a folder that is not a Nix link is left alone.
#
# The Intel GPU driver (intel-compute-runtime) comes from the system: hardware.graphics with
# extraPackages = [ pkgs.intel-compute-runtime ], at /run/opengl-driver. The NixOS module sets this up.
{
  lib,
  common,
  runCommand,
  bash,
  coreutils,
  level-zero,
  zlib,
  stdenv,
}:

let
  inherit (common)
    engineVersion
    productVersion
    oneapi
    mainEnginePackage
    q4LiteEnginePackage
    glimmerEnginePackage
    dsv41EnginePackage
    terminalBundle
    componentFolder
    ;

  # The oneAPI runtime opens the Level Zero loader and some MKL parts by name (dlopen), so the engine's own RPATH is not
  # enough: without the loader on this path the SYCL runtime finds no GPU. The same list as the Docker image, with the
  # driver taken from the system.
  runtimeLibPath = lib.concatStringsSep ":" [
    "${level-zero}/lib"
    "${oneapi}/compiler/latest/lib"
    "${oneapi}/mkl/latest/lib"
    "${stdenv.cc.cc.lib}/lib"
    "${zlib}/lib"
    "/run/opengl-driver/lib"
  ];

  links = [
    {
      dir = "engine";
      target = mainEnginePackage;
    }
    {
      dir = "shapes/q4_lite/engine";
      target = q4LiteEnginePackage;
    }
    {
      dir = "shapes/glimmer/engine";
      target = glimmerEnginePackage;
    }
    {
      dir = "shapes/dsv41/engine";
      target = dsv41EnginePackage;
    }
  ];

  # sycl-ls is how the Terminal tells an Intel GPU is here (strata_control/engine_component.py detect_backend); the Docker image
  # has it on PATH too. Only this one tool, not the whole compiler bin folder.
  probeTools = runCommand "strata-probe-tools" { } ''
    mkdir -p "$out/bin"
    ln -s ${oneapi}/compiler/latest/bin/sycl-ls "$out/bin/sycl-ls"
  '';

  linkEngines = lib.concatMapStrings (l: ''
    link_engine "$comp/${l.dir}" ${lib.escapeShellArg componentFolder} ${l.target}
  '') links;

  wrapper = ''
    #!${bash}/bin/bash
    # strata (Nix): see nix/strata.nix.
    set -eu
    PATH=${coreutils}/bin''${PATH:+:$PATH}

    data="''${XDG_DATA_HOME:-$HOME/.local/share}/strata"
    comp="''${STRATA_COMPONENTS_DIR:-$data/components}"

    # $1: the engine folder in the component folder, $2: the package's folder name, $3: the package in the store
    link_engine() {
      mkdir -p "$1"
      for old in "$1"/*; do
        [ -L "$old" ] || continue
        [ "$old" = "$1/$2" ] && continue
        case "$(readlink "$old")" in /nix/store/*) rm -f "$old" ;; esac
      done
      if [ -L "$1/$2" ]; then
        [ "$(readlink "$1/$2")" = "$3" ] || ln -sfn "$3" "$1/$2"
      elif [ -e "$1/$2" ]; then
        echo "strata (Nix): $1/$2 is not a link made by Nix, so the engine of this package is not linked there; that folder is used instead." >&2
      else
        ln -s "$3" "$1/$2"
      fi
    }
    ${linkEngines}
    export STRATA_COMPONENTS_DIR="$comp"
    export STRATA_INSTALL_DIR="''${STRATA_INSTALL_DIR:-$(dirname "$comp")/install}"

    # Nix updates this package; the Terminal must not replace itself or download an engine that cannot run on NixOS.
    export STRATA_NO_HANDOVER=1
    case "''${1:-} ''${2:-}" in
      "update "* | "components update" | "components rollback")
        echo "strata (Nix): this Strata is installed with Nix, so Nix updates it (for example: nix flake update, then rebuild). Models are not affected." >&2
        exit 5 ;;
    esac

    # Upstream does not list Linux SYCL for DeepSeek yet; this package builds that engine itself.
    export STRATA_DSV41_BACKENDS="''${STRATA_DSV41_BACKENDS:-sycl}"

    export PATH=${probeTools}/bin:$PATH
    export LD_LIBRARY_PATH=${runtimeLibPath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
    export ONEAPI_DEVICE_SELECTOR="''${ONEAPI_DEVICE_SELECTOR:-level_zero:gpu}"
    export ZES_ENABLE_SYSMAN="''${ZES_ENABLE_SYSMAN:-1}"
    export PYTHONDONTWRITEBYTECODE=1
    exec ${terminalBundle}/bin/strata "$@"
  '';
in
runCommand "strata-${productVersion}"
  {
    passAsFile = [ "wrapper" ];
    inherit wrapper;
    passthru = {
      inherit
        engineVersion
        mainEnginePackage
        q4LiteEnginePackage
        terminalBundle
        ;
    };
    meta = {
      description = "Strata local LLM server (Terminal + SYCL engines) for Intel Arc on NixOS";
      homepage = "https://github.com/Niko1221/Strata";
      platforms = [ "x86_64-linux" ];
      mainProgram = "strata";
    };
  }
  ''
    install -Dm0755 "$wrapperPath" "$out/bin/strata"
  ''
