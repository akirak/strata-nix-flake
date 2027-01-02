# The parts both the native package (strata.nix) and the Docker image (docker.nix) are made of: the SYCL engines, the
# picture reader and the Terminal bundle.
{
  lib,
  root,
  stdenv,
  cmake,
  ninja,
  python3,
  runCommand,
  python312,
  intel-oneapi-toolkit,
  level-zero,
  zlib,
}:

let
  # Only the engine sources, the Terminal, and the packaging scripts are needed in the image build.
  source = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions [
      (root + "/engine")
      (root + "/terminal")
      (root + "/tools")
      (root + "/notices")
      (root + "/LICENSE")
      (root + "/docs/MANAGEMENT_PROTOCOL.md")
      (root + "/docs/TERMINAL_LAUNCH.md")
    ];
  };

  firstLineWith =
    prefix: file:
    lib.removeSuffix "\r"
      (lib.findFirst (line: lib.hasPrefix prefix line) "" (lib.splitString "\n" (builtins.readFile file)));

  engineVersion =
    let
      line = firstLineWith "project(strata VERSION " (root + "/engine/CMakeLists.txt");
      match = builtins.match "project\\(strata VERSION ([0-9]+(\\.[0-9]+)*).*" line;
    in
    if match == null then
      throw "flake.nix: cannot read the engine version from engine/CMakeLists.txt"
    else
      builtins.head match;

  productVersion =
    let
      line = firstLineWith "PRODUCT_VERSION = " (root + "/terminal/strata_cli/__init__.py");
      match = builtins.match "PRODUCT_VERSION = \"([^\"]+)\"" line;
    in
    if match == null then
      throw "flake.nix: cannot read the product version from terminal/strata_cli/__init__.py"
    else
      builtins.head match;

  # The Intel oneAPI pieces the engine needs: the DPC++ compiler and oneMKL. The rest of the toolkit
  # (Fortran, MPI, VTune, ...) is not installed.
  oneapi = intel-oneapi-toolkit.override {
    components = [
      "intel.oneapi.lin.dpcpp-cpp-compiler"
      "intel.oneapi.lin.mkl.devel"
    ];
  };

  buildSyclEngine =
    {
      geometry ? null,
    }:
    oneapi.stdenv.mkDerivation {
      pname = if geometry == null then "strata-sycl" else "strata-sycl-${geometry}";
      version = engineVersion;
      dontUnpack = true;
      nativeBuildInputs = [
        cmake
        ninja
      ];
      buildInputs = [
        oneapi
        level-zero
        zlib
      ];
      # icpx device code cannot consume the host glibc fortify macros.
      hardeningDisable = [
        "fortify"
        "fortify3"
      ];

      configurePhase = ''
        runHook preConfigure
        cmake -S ${source}/engine/sycl -B build -G Ninja \
          -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_C_COMPILER=icx \
          -DCMAKE_CXX_COMPILER=icpx \
          -DSTRATA_SYCL_PARITY=OFF \
          -DSTRATA_SYCL_IQ_DECODE_FAST=ON \
          ${lib.optionalString (geometry != null) "-DSTRATA_GEOMETRY=${geometry}"}
        runHook postConfigure
      '';

      buildPhase = ''
        runHook preBuild
        cmake --build build --target strata -j "$NIX_BUILD_CORES"
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        install -Dm0755 build/strata "$out/bin/strata"
        runHook postInstall
      '';
    };

  buildVision = stdenv.mkDerivation {
    pname = "strata-vision";
    version = engineVersion;
    dontUnpack = true;
    nativeBuildInputs = [
      cmake
      ninja
    ];
    configurePhase = ''
      runHook preConfigure
      cmake -S ${source}/terminal/tools/vision -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DSTRATA_PORTABLE=ON \
        -DSTRATA_VISION_CUDA=OFF \
        -DSTRATA_VISION_HIP=OFF \
        -DSTRATA_VISION_SYCL=OFF \
        -DSTRATA_VISION_METAL=OFF \
        -DSTRATA_VISION_ORACLES=OFF
      runHook postConfigure
    '';
    buildPhase = ''
      runHook preBuild
      cmake --build build --target strata-vision -j "$NIX_BUILD_CORES"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm0755 build/bin/strata-vision "$out/bin/strata-vision"
      runHook postInstall
    '';
  };

  # Package a built engine as a Strata engine component. The runtime libraries stay in the Nix store
  # closure inside the image; no library is copied out of the store.
  mkEnginePackage =
    {
      engine,
      componentId,
      shape ? "",
      reader ? null,
    }:
    runCommand "${componentId}-sycl-package"
      {
        nativeBuildInputs = [ python3 ];
        ENGINE_VERSION = engineVersion;
        COMPONENT_ID = componentId;
        SHAPE = shape;
        BUILD_ID = "nix-${engineVersion}-oneapi-${oneapi.version}";
      }
      ''
                  mkdir -p "$out"
                  install -m0755 ${engine}/bin/strata "$out/strata"
                  ${lib.optionalString (reader != null) ''
                    install -m0755 ${reader}/bin/strata-vision "$out/strata-vision"
                  ''}
                  cat > "$out/BUILD.json" <<'JSON'
                  {
                    "version": "${engineVersion}",
                    "source": "flake.nix (Nix build)",
                    "backend": "sycl",
                    "archs": "intel-arc",
                    "portable": false,
                    "sycl": "oneAPI DPC++ ${oneapi.version} (JIT from SPIR-V)"
                  }
        JSON
                  python3 - <<'PY'
        import hashlib
        import json
        import os
        from pathlib import Path

        out = Path(os.environ["out"])
        paths = ["strata"]
        for extra in ("strata-vision", "BUILD.json"):
            if (out / extra).is_file():
                paths.append(extra)
        files = []
        for rel in paths:
            path = out / rel
            files.append({
                "path": rel,
                "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                "bytes": path.stat().st_size,
            })
        shape = os.environ.get("SHAPE", "")
        manifest = {
            "schema_version": 2,
            "id": os.environ["COMPONENT_ID"],
            "name": os.environ["COMPONENT_ID"],
            "version": os.environ["ENGINE_VERSION"],
            "platform": "linux-x86_64",
            "backend": "sycl",
            "archs": ["intel-arc"],
            "min_driver": {},
            "build_id": os.environ["BUILD_ID"],
            "entrypoint": "strata",
            "files": files,
            "signature": None,
        }
        if shape:
            manifest["shape"] = shape
            manifest["features"] = ["strata_on_main", "strata_vision"]
        (out / "engine-component.json").write_text(json.dumps(manifest, indent=1) + "\n", encoding="utf-8")
        PY
      '';

  mainEnginePackage = mkEnginePackage {
    engine = buildSyclEngine { geometry = null; };
    componentId = "strata-engine";
  };

  q4LiteEnginePackage = mkEnginePackage {
    engine = buildSyclEngine { geometry = "q4_lite"; };
    componentId = "strata-q4-lite";
    shape = "q4_lite";
    reader = buildVision;
  };

  glimmerEngine = oneapi.stdenv.mkDerivation {
    pname = "strata-glimmer-sycl";
    version = engineVersion;
    dontUnpack = true;
    nativeBuildInputs = [ cmake ninja ];
    buildInputs = [ oneapi level-zero zlib ];
    hardeningDisable = [ "fortify" "fortify3" ];
    configurePhase = ''
      runHook preConfigure
      cmake -S ${source}/engine/src/glimmer -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER=icx \
        -DCMAKE_CXX_COMPILER=icpx \
        -DGLIMMER_VERSION=${engineVersion} \
        -DSTRATA_ENABLE_SYCL=ON \
        -DSTRATA_SYCL_AOT= \
        -DSTRATA_BUILD_TESTS=OFF
      runHook postConfigure
    '';
    buildPhase = ''
      runHook preBuild
      cmake --build build --target strata-glimmer -j "$NIX_BUILD_CORES"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm0755 build/strata-glimmer "$out/bin/strata-glimmer"
      runHook postInstall
    '';
  };

  # glibc 2.44 declares rsqrtf in the global namespace, which conflicts with the
  # compatibility header's `using` declaration. Keep the rest of the engine tree
  # symlinked and copy only dsv41 to apply that small compatibility patch.
  dsv41EngineSource = runCommand "strata-dsv41-engine-source" { } ''
    mkdir -p "$out/src"
    for entry in ${source}/engine/*; do
      name=$(basename "$entry")
      if [ "$name" != src ]; then
        ln -s "$entry" "$out/$name"
      fi
    done
    for entry in ${source}/engine/src/*; do
      name=$(basename "$entry")
      if [ "$name" != dsv41 ]; then
        ln -s "$entry" "$out/src/$name"
      fi
    done
    cp -r ${source}/engine/src/dsv41 "$out/src/dsv41"
    chmod -R u+w "$out/src/dsv41"
    substituteInPlace "$out/src/dsv41/sycl/compat/sycl_preinclude.h" \
      --replace-fail \
      'using strata::ds4::sycl_compat::rsqrtf;' \
      '#if !defined(__GLIBC__) || !__GLIBC_USE (IEC_60559_FUNCS_EXT_C23)
using strata::ds4::sycl_compat::rsqrtf;
#endif'
  '';

  dsv41Engine = oneapi.stdenv.mkDerivation {
    pname = "strata-dsv41-sycl";
    version = engineVersion;
    dontUnpack = true;
    nativeBuildInputs = [ cmake ninja ];
    buildInputs = [ oneapi level-zero zlib ];
    hardeningDisable = [ "fortify" "fortify3" ];
    configurePhase = ''
      runHook preConfigure
      cmake -S ${dsv41EngineSource}/src/dsv41/sycl -B build -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER=icx \
        -DCMAKE_CXX_COMPILER=icpx \
        -DSTRATA_BUILD_TESTS=OFF \
        -DSTRATA_SYCL_AOT= \
        -DSTRATA_BUILD_ID=nix-${engineVersion}
      runHook postConfigure
    '';
    buildPhase = ''
      runHook preBuild
      cmake --build build --target strata-dsv41 -j "$NIX_BUILD_CORES"
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm0755 build/strata-dsv41 "$out/bin/strata-dsv41"
      runHook postInstall
    '';
  };

  mkShapeEnginePackage =
    {
      engine,
      componentId,
      shape,
      program,
    }:
    runCommand "${componentId}-sycl-package" { nativeBuildInputs = [ python3 ]; } ''
      mkdir -p "$out"
      install -m0755 ${engine}/bin/${program} "$out/${program}"
      python3 - "$out" <<'PY'
      import hashlib, json, sys
      from pathlib import Path
      out = Path(sys.argv[1])
      data = (out / "${program}").read_bytes()
      manifest = {
          "schema_version": 2,
          "id": "${componentId}",
          "name": "${componentId}",
          "shape": "${shape}",
          "version": "${engineVersion}",
          "platform": "linux-x86_64",
          "backend": "sycl",
          "archs": ["intel-arc"],
          "min_driver": {},
          "build_id": "nix-${engineVersion}",
          "entrypoint": "${program}",
          "files": [{"path": "${program}", "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)}],
          "signature": None,
      }
      (out / "engine-component.json").write_text(json.dumps(manifest, indent=1))
      PY
    '';

  glimmerEnginePackage = mkShapeEnginePackage {
    engine = glimmerEngine;
    componentId = "strata-glimmer";
    shape = "glimmer";
    program = "strata-glimmer";
  };

  dsv41EnginePackage = mkShapeEnginePackage {
    engine = dsv41Engine;
    componentId = "strata-dsv41";
    shape = "dsv41";
    program = "strata-dsv41";
  };

  python = python312.withPackages (
    ps: with ps; [
      jinja2
      numpy
      pillow
      psutil
      pyyaml
      regex
      requests
      rich
      textual
      tqdm
      truststore
      zstandard
    ]
  );

  terminalBundle =
    runCommand "strata-terminal-bundle"
      {
        nativeBuildInputs = [ python3 ];
        src = source;
        inherit engineVersion;
      }
      ''
                mkdir -p "$out/bin" "$out/python/bin" "$out/tools"
                ln -s ${python}/bin/python3 "$out/python/bin/python3"
                python3 - <<'PY'
        import importlib.util
        import os
        import shutil
        from pathlib import Path

        src = Path(os.environ["src"])
        out = Path(os.environ["out"])
        spec = importlib.util.spec_from_file_location("package_terminal", src / "tools/packaging/package_terminal.py")
        package_terminal = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(package_terminal)

        for item in package_terminal.PAYLOAD:
            source = package_terminal.source_of(item)
            dest = out / item
            dest.parent.mkdir(parents=True, exist_ok=True)
            if source.is_dir():
                shutil.copytree(source, dest, ignore=package_terminal.ignore, dirs_exist_ok=True)
            else:
                shutil.copy2(source, dest)

        for item in package_terminal.TOOLS_SUBSET:
            shutil.copy2(src / "terminal" / "tools" / item, out / "tools" / item)

        # Input files in the Nix store are read-only; the installer merge may replace or remove files staged above.
        for path in [out, *out.rglob("*")]:
            if not path.is_symlink():
                path.chmod(path.stat().st_mode | 0o200)

        package_terminal.add_installer(out, package_terminal.ROOT)
        shutil.copy2(src / "terminal" / "bin" / "strata", out / "bin" / "strata")
        (out / "bin" / "strata").chmod(0o755)
        PY
                # DeepSeek is prepared by setup.py itself, not by the Intel pack step (which only knows the Qwen families).
                substituteInPlace "$out/strata_cli/launch/runner.py" \
                  --replace-fail \
                  'if self.is_native_strata_family() or sys.platform == "darwin":' \
                  'if self.is_native_strata_family() or self.s.family == "deepseek41" or sys.platform == "darwin":'

                printf '%s\n' "$engineVersion" > "$out/VERSION"
      '';

in
{
  inherit
    source
    engineVersion
    productVersion
    oneapi
    buildVision
    mainEnginePackage
    q4LiteEnginePackage
    glimmerEnginePackage
    dsv41EnginePackage
    python
    terminalBundle
    ;
  # The folder name of an engine package under <components>/engine/ (and <components>/shapes/<shape>/engine/).
  componentFolder = "${engineVersion}-linux-x86_64-sycl";
}
