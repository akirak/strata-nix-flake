# NixOS module: services.strata runs `strata launch --no-tui` as a system service and watches it, the way the Docker
# image's entrypoint does (tools/docker/entrypoint.sh).
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.strata;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    optionals
    escapeShellArgs
    ;

  stateDir = "/var/lib/strata";
  preset = "nixos";

  optArg =
    flag: value:
    optionals (value != null) [
      flag
      (toString value)
    ];

  launchArgs = [
    "launch"
    "--no-tui"
    "--yes"
    "--access"
    cfg.access
    "--port"
    (toString cfg.port)
    "--data-dir"
    "${stateDir}/models"
  ]
  ++ optArg "--listen" cfg.listenAddress
  ++ optArg "--family" cfg.family
  ++ optArg "--model" cfg.model
  ++ optArg "--model-path" cfg.modelPath
  ++ optArg "--context" cfg.context
  ++ optArg "--vision" cfg.vision
  ++ optArg "--parallel" cfg.parallel
  ++ cfg.extraArgs
  ++ [
    "--save-preset"
    preset
  ];

  strata = lib.getExe cfg.package;

  start = pkgs.writeShellScript "strata-start" ''
    set -u
    key_args=()
    if [ -n "''${CREDENTIALS_DIRECTORY:-}" ] && [ -r "$CREDENTIALS_DIRECTORY/api-key" ]; then
      STRATA_LAUNCH_KEY=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/api-key"); export STRATA_LAUNCH_KEY
      key_args=(--api-key-env STRATA_LAUNCH_KEY)
    fi

    # Sets up (downloads the model the first time; finished steps are not repeated), starts the server and returns.
    ${strata} ${escapeShellArgs launchArgs} "''${key_args[@]}" || exit $?

    # Keep the key in use where root can read it (the service runs as a dynamic user).
    ( umask 077; ${strata} launch --show-key --preset ${preset} > ${stateDir}/api-key 2>/dev/null ) || true
    [ -s ${stateDir}/api-key ] || rm -f ${stateDir}/api-key

    # Stay up while the server is ready; leave (so systemd restarts it) when it is gone.
    bad=0
    while :; do
      sleep 10
      if ${strata} launch --status --output json 2>/dev/null | grep -q '"state": *"ready"'; then bad=0; else bad=$((bad + 1)); fi
      if [ "$bad" -ge 3 ]; then
        echo "The Strata server is no longer running; its log is in ${stateDir}/share/strata/install." >&2
        exit 1
      fi
    done
  '';
in
{
  options.services.strata = {
    enable = mkEnableOption "Strata, a local LLM server for Intel Arc graphics cards (SYCL)";

    package = mkOption {
      type = types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.strata-sycl;
      defaultText = lib.literalExpression "strata.packages.\${system}.strata-sycl";
      description = "The Strata package (the Terminal with the SYCL engines).";
    };

    configureGraphics = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Turn on hardware.graphics and add intel-compute-runtime, the Intel GPU driver the engine needs (Level Zero).
        Turn it off if you set up the graphics stack yourself.
      '';
    };

    access = mkOption {
      type = types.enum [
        "local"
        "lan"
        "address"
        "tailscale"
        "cloudflare"
      ];
      default = "local";
      description = ''
        Who can reach the server: local (this computer only), lan (your network), address (only listenAddress), tailscale or
        cloudflare. Beyond this computer an API key is used: apiKeyFile, or one Strata makes and keeps in its state.
      '';
    };

    listenAddress = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "With access = \"address\": the one address of this computer to serve on.";
    };

    port = mkOption {
      type = types.port;
      default = 8080;
      description = "The port of the API server and its web page.";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the port in the firewall (useful with access = \"lan\" or \"address\").";
    };

    apiKeyFile = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/run/secrets/strata-api-key";
      description = ''
        A file with the API key clients must send. It is read through systemd's credentials and never copied into the Nix
        store. Without it Strata makes a key when the server is shared beyond this computer. Either way the key in use is
        written to /var/lib/strata/api-key (readable by root only) once the server is serving.
      '';
    };

    family = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "qwen";
      description = "The model family (strata launch --family). Null: Strata chooses.";
    };

    model = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "q2_0";
      description = "The model size (strata launch --model). Null: Strata picks one for the card.";
    };

    modelPath = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Model files you already have: a folder of shards or one .gguf, .strata or .safetensors file. The service must be able
        to read it (it runs as a dynamic user).
      '';
    };

    context = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "64k";
      description = "How much text it remembers at once: 32k, 64k, 128k, 256k or a number of tokens.";
    };

    vision = mkOption {
      type = types.nullOr (
        types.enum [
          "off"
          "on"
          "gpu"
          "cpu"
        ]
      );
      default = null;
      description = "Let the model read pictures.";
    };

    parallel = mkOption {
      type = types.nullOr (types.ints.between 1 64);
      default = null;
      description = "Requests answered at the same time. Null: fit to the card.";
    };

    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "--gpu"
        "0"
        "--set"
        "prefill=65536"
      ];
      description = "More `strata launch` flags (all of them: strata launch --help).";
    };
  };

  config = mkIf cfg.enable {
    hardware.graphics = mkIf cfg.configureGraphics {
      enable = true;
      extraPackages = [ pkgs.intel-compute-runtime ];
    };

    environment.systemPackages = [ cfg.package ];

    networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.strata = {
      description = "Strata local LLM server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];

      environment = {
        HOME = stateDir;
        XDG_DATA_HOME = "${stateDir}/share";
        XDG_STATE_HOME = "${stateDir}/state";
        XDG_CONFIG_HOME = "${stateDir}/config";
        XDG_CACHE_HOME = "/var/cache/strata";
        PYTHONUNBUFFERED = "1";
      };

      serviceConfig = {
        Type = "simple";
        ExecStart = start;
        ExecStop = "${strata} launch --stop --preset ${preset}";
        Restart = "on-failure";
        RestartSec = 30;
        TimeoutStopSec = 120;

        DynamicUser = true;
        StateDirectory = "strata";
        CacheDirectory = "strata";
        WorkingDirectory = stateDir;
        SupplementaryGroups = [
          "render"
          "video"
        ];
        LoadCredential = mkIf (cfg.apiKeyFile != null) [ "api-key:${cfg.apiKeyFile}" ];

        # The engine reads tens of GB of model files and locks memory; the SYCL runtime compiles GPU code at run time.
        LimitMEMLOCK = "infinity";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = lib.mkDefault (cfg.modelPath == null);
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
      };
    };
  };
}
