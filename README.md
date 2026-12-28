# strata-nix-flake

A Nix flake that packages [Strata](https://github.com/Niko1221/Strata), a local LLM server, for NixOS on **Intel Arc
graphics cards** (SYCL / Level Zero).

It provides:

- a native `strata` package (the Strata Terminal with the SYCL engines built from source),
- a NixOS module, `services.strata`, that runs the server as a systemd service,
- an OCI/Docker image built with [nix2container](https://github.com/nlewo/nix2container).

Only `x86_64-linux` is supported. The engines are built with Intel oneAPI (DPC++ and oneMKL), which is unfree; the
flake enables `allowUnfree` for its own nixpkgs instance, so you do not need to change your configuration for that.

## Outputs

| Output                            | Description                                                             |
| --------------------------------- | ----------------------------------------------------------------------- |
| `packages.x86_64-linux.default`   | The `strata` command: Terminal + SYCL engines (same as `strata-sycl`)   |
| `packages.x86_64-linux.strata-sycl` | Same as `default`                                                     |
| `packages.x86_64-linux.engine`    | The main SYCL engine as a Strata engine component                       |
| `packages.x86_64-linux.engine-dsv41` | The `dsv41` engine shape (`strata-dsv41`), for DeepSeek-V4.1-Flash-1214 |
| `packages.x86_64-linux.engine-glimmer` | The `glimmer` engine shape (`strata-glimmer`), for Muse-Glimmer 1.5 30B |
| `packages.x86_64-linux.engine-q4-lite` | The `q4_lite` engine shape, bundled with the `strata-vision` reader |
| `packages.x86_64-linux.docker`    | The Docker image `strata:<version>-sycl`, built with nix2container      |
| `nixosModules.default`            | The `services.strata` NixOS module                                      |

The upstream Strata source is the `strata` flake input (non-flake). Run `nix flake update strata` to follow upstream.

## Using the package

```sh
nix build .#default
./result/bin/strata --help
```

The package needs the Intel GPU driver (`intel-compute-runtime`) from the system at `/run/opengl-driver`. On NixOS:

```nix
hardware.graphics = {
  enable = true;
  extraPackages = [ pkgs.intel-compute-runtime ];
};
```

(The NixOS module does this for you; see `configureGraphics` below.)

### How the wrapper works

Strata expects a writable component folder, which the Nix store is not. The `strata` wrapper therefore:

- keeps a per-user component folder (`$STRATA_COMPONENTS_DIR`, by default `$XDG_DATA_HOME/strata/components`) and
  symlinks the engines of the current package into it on every start. Stale links to other Nix store paths are
  replaced; folders not created by Nix are left alone.
- sets `LD_LIBRARY_PATH` so the oneAPI runtime can `dlopen` the Level Zero loader and MKL, and puts `sycl-ls` on
  `PATH` for GPU detection.
- disables Strata's self-update: `strata update`, `strata components update` and `strata components rollback` exit
  with a message. Update with `nix flake update` and rebuild instead. Downloaded models are not affected.

## NixOS module

Add the flake to your system flake and import the module:

```nix
{
  inputs.strata.url = "github:<owner>/strata-nix-flake";

  outputs = { nixpkgs, strata, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        strata.nixosModules.default
        {
          services.strata = {
            enable = true;
            access = "lan";
            openFirewall = true;
            context = "64k";
          };
        }
      ];
    };
  };
}
```

The service runs `strata launch --no-tui` as a systemd service with a dynamic user (in the `render` and `video`
groups). On first start it downloads a model into `/var/lib/strata/models`; completed setup steps are not repeated.
It then polls the server and exits (so systemd restarts it) if the server stops being ready.

### Options

| Option              | Default         | Description                                                                                      |
| ------------------- | --------------- | ------------------------------------------------------------------------------------------------ |
| `enable`            | `false`         | Enable the Strata service.                                                                       |
| `package`           | `strata-sycl`   | The Strata package to use.                                                                       |
| `configureGraphics` | `true`          | Enable `hardware.graphics` and add `intel-compute-runtime`.                                      |
| `access`            | `"local"`       | Who can reach the server: `local`, `lan`, `address`, `tailscale` or `cloudflare`.                |
| `listenAddress`     | `null`          | With `access = "address"`: the single address to serve on.                                       |
| `port`              | `8080`          | Port of the API server and its web page.                                                         |
| `openFirewall`      | `false`         | Open `port` in the firewall.                                                                     |
| `apiKeyFile`        | `null`          | File containing the API key, loaded via systemd credentials (never copied to the store).         |
| `family`            | `null`          | Model family (`--family`), e.g. `"qwen"`. `null` lets Strata choose.                             |
| `model`             | `null`          | Model size (`--model`), e.g. `"q2_0"`. `null` picks one for the card.                            |
| `modelPath`         | `null`          | Existing model files: a folder of shards or a `.gguf`, `.strata` or `.safetensors` file.         |
| `context`           | `null`          | Context size: `32k`, `64k`, `128k`, `256k` or a number of tokens.                                |
| `vision`            | `null`          | Image input: `off`, `on`, `gpu` or `cpu`.                                                        |
| `parallel`          | `null`          | Concurrent requests (1–64). `null` fits to the card.                                             |
| `extraArgs`         | `[ ]`           | Extra `strata launch` flags, e.g. `[ "--gpu" "0" "--set" "prefill=65536" ]`.                     |

### API key

When the server is reachable beyond the local machine, clients need an API key. Either provide one with `apiKeyFile`
or let Strata generate one. In both cases the key in use is written to `/var/lib/strata/api-key` (readable by root
only) once the server is up:

```sh
sudo cat /var/lib/strata/api-key
```

### Notes

- `modelPath` must be readable by the dynamic service user. When it is set, `ProtectHome` is no longer enabled by
  default.
- State lives in `/var/lib/strata`; server logs are under `/var/lib/strata/share/strata/install`.

## Docker image

The image mirrors the upstream Docker image (`tini` → `entrypoint.sh run`, port 8080, data volume at `/data`), but
is built entirely from Nix with nix2container.

```sh
# Load into the local Docker daemon
nix run .#docker.copyToDockerDaemon

# Or push to a registry
nix run .#docker.copyTo -- docker://registry.example.com/strata:latest
```

Run it with access to the Intel GPU:

```sh
docker run --rm -it \
  --device /dev/dri \
  -p 8080:8080 \
  -v strata-data:/data \
  strata:<version>-sycl
```

See the upstream [Docker documentation](https://github.com/Niko1221/Strata/blob/main/docs/DOCKER.md) for the
entrypoint's commands and environment variables.

## Layout

```
flake.nix        flake inputs and outputs
nix/common.nix   shared parts: SYCL engines, strata-vision, Python environment, Terminal bundle
nix/strata.nix   the native `strata` wrapper package
nix/module.nix   the services.strata NixOS module
nix/docker.nix   the nix2container image
```

## License

The Nix expressions in this repository package third-party software. Strata itself is distributed under its own
[license](https://github.com/Niko1221/Strata/blob/main/LICENSE); Intel oneAPI is unfree software.
