# The Strata Docker image for Linux on Intel Arc (SYCL), built with nix2container.
{
  lib,
  common,
  root,
  stdenv,
  runCommand,
  python3,
  level-zero,
  zlib,
  intel-compute-runtime,
  bash,
  coreutils,
  tini,
  cacert,
  findutils,
  gnugrep,
  gnused,
  gawk,
  procps,
  gnutar,
  gzip,
  xz,
  zstd,
  openssl,
  n2c,
}:

let
  inherit (common)
    engineVersion
    productVersion
    oneapi
    mainEnginePackage
    q4LiteEnginePackage
    python
    terminalBundle
    ;

  imageRoot =
    runCommand "strata-sycl-image-root"
      {
        nativeBuildInputs = [ python3 ];
      }
      ''
        mkdir -p \
          "$out/opt/strata/components/engine/${engineVersion}-linux-x86_64-sycl" \
          "$out/opt/strata/components/shapes/q4_lite/engine/${engineVersion}-linux-x86_64-sycl" \
          "$out/opt/strata/runtime" \
          "$out/bin" "$out/usr/bin" "$out/usr/local/bin" \
          "$out/etc/ssl/certs" "$out/etc/OpenCL/vendors" \
          "$out/run/opengl-driver/lib" "$out/run/opengl-driver/etc/OpenCL/vendors" \
          "$out/data" "$out/tmp"

        cp -a ${terminalBundle}/. "$out/opt/strata/terminal/"
        cp -a ${mainEnginePackage}/. "$out/opt/strata/components/engine/${engineVersion}-linux-x86_64-sycl/"
        cp -a ${q4LiteEnginePackage}/. "$out/opt/strata/components/shapes/q4_lite/engine/${engineVersion}-linux-x86_64-sycl/"

        tr -d '\r' < ${root + "/tools/docker/entrypoint.sh"} > "$out/opt/strata/entrypoint.sh"
        tr -d '\r' < ${root + "/tools/docker/healthcheck.sh"} > "$out/opt/strata/healthcheck.sh"
        tr -d '\r' < ${root + "/tools/docker/strata-wrapper.sh"} > "$out/usr/local/bin/strata"
        chmod 0755 "$out/opt/strata/entrypoint.sh" "$out/opt/strata/healthcheck.sh" "$out/usr/local/bin/strata"

        chmod 1777 "$out/tmp"

        ln -s ${bash}/bin/bash "$out/bin/sh"
        ln -s ${coreutils}/bin/env "$out/usr/bin/env"
        ln -s ${tini}/bin/tini "$out/usr/bin/tini"

        ln -s ${cacert}/etc/ssl/certs/ca-bundle.crt "$out/etc/ssl/certs/ca-certificates.crt"
        ln -s ${oneapi}/compiler/latest/bin/sycl-ls "$out/usr/local/bin/sycl-ls"
        ln -s ${intel-compute-runtime}/lib/libze_intel_gpu.so.1 "$out/run/opengl-driver/lib/libze_intel_gpu.so.1"
        ln -s ${intel-compute-runtime}/lib/libze_intel_gpu.so.1 "$out/run/opengl-driver/lib/libze_intel_gpu.so"
        ln -s ${intel-compute-runtime}/etc/OpenCL/vendors/intel-neo.icd "$out/etc/OpenCL/vendors/intel-neo.icd"
        ln -s ${intel-compute-runtime}/etc/OpenCL/vendors/intel-neo.icd "$out/run/opengl-driver/etc/OpenCL/vendors/intel-neo.icd"

        for pkg in \
          ${oneapi} \
          ${level-zero} \
          ${intel-compute-runtime} \
          ${python} \
          ${tini} \
          ${bash} \
          ${coreutils} \
          ${findutils} \
          ${gnugrep} \
          ${gnused} \
          ${gawk} \
          ${procps} \
          ${gnutar} \
          ${gzip} \
          ${xz} \
          ${zstd} \
          ${openssl} \
          ${cacert} \
          ${stdenv.cc.cc.lib}
        do
          ln -s "$pkg" "$out/opt/strata/runtime/$(basename "$pkg")"
        done
      '';

  runtimeBinPath = lib.makeBinPath [
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    procps
    gnutar
    gzip
    xz
    zstd
    bash
    openssl
  ];

  runtimeLibPath = lib.concatStringsSep ":" [
    "${level-zero}/lib"
    "${oneapi}/compiler/latest/lib"
    "${oneapi}/mkl/latest/lib"
    "${intel-compute-runtime}/lib"
    "${stdenv.cc.cc.lib}/lib"
    "${zlib}/lib"
    "/run/opengl-driver/lib"
  ];

  dockerImage = n2c.buildImage {
    name = "strata";
    tag = "${productVersion}-sycl";
    copyToRoot = [ imageRoot ];
    maxLayers = 100;
    config = {
      Env = [
        "PATH=${runtimeBinPath}:/usr/local/bin:/usr/bin:/bin"
        "LD_LIBRARY_PATH=${runtimeLibPath}"
        "STRATA_COMPONENTS_DIR=/opt/strata/components"
        "STRATA_INSTALL_DIR=/data/install"
        "XDG_STATE_HOME=/data/state"
        "XDG_CONFIG_HOME=/data/config"
        "HOME=/data/home"
        "PORT=8080"
        "LANG=C.UTF-8"
        "PYTHONUNBUFFERED=1"
        "PYTHONNOUSERSITE=1"
        "STRATA_IN_DOCKER=1"
        "SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt"
        "SSL_CERT_DIR=${cacert}/etc/ssl/certs"
        "SYCL_CACHE_PERSISTENT=0"
        "ZES_ENABLE_SYSMAN=1"
        "ONEAPI_DEVICE_SELECTOR=level_zero:gpu"
        "ONEAPI_ROOT=${oneapi}"
        "MKLROOT=${oneapi}/mkl/latest"
      ];
      Entrypoint = [
        "/usr/bin/tini"
        "--"
        "/opt/strata/entrypoint.sh"
      ];
      Cmd = [ "run" ];
      ExposedPorts = {
        "8080/tcp" = { };
      };
      Volumes = {
        "/data" = { };
      };
      Labels = {
        "org.opencontainers.image.title" = "Strata";
        "org.opencontainers.image.source" = "https://github.com/Niko1221/Strata";
        "org.opencontainers.image.url" = "https://github.com/Niko1221/Strata";
        "org.opencontainers.image.documentation" =
          "https://github.com/Niko1221/Strata/blob/main/docs/DOCKER.md";
        "org.opencontainers.image.description" =
          "Strata local LLM server (Terminal + engine packages), flavor sycl (Intel Arc)";
        "org.opencontainers.image.version" = productVersion;
        "org.opencontainers.image.licenses" = "see LICENSE";
        "com.strata.flavor" = "sycl";
        "com.strata.engine" = "${engineVersion}-linux-x86_64-sycl";
      };
      StopSignal = "SIGTERM";
    };
    meta.description = "Strata Docker image for Linux on Intel Arc (SYCL)";
  };

in
dockerImage
