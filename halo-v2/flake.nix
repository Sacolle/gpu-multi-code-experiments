{
    description = "Flake para o experimento do star-fletcher com troca de halo (branch halo), versão 2: todas as execuções com IO.";

    inputs = {
        nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
        experiments.url = "github:Sacolle/experiments-nix";
        flake-utils.url = "github:numtide/flake-utils";

        StarPU = {
            url = "github:Sacolle/nix-starpu";
            inputs.nixpkgs.follows = "nixpkgs";
        };

        star-fletcher-halo = {
            url = "github:Sacolle/star-fletcher?ref=halo";
            inputs.nixpkgs.follows = "nixpkgs";
        };

        fletcher-base = {
            url = "github:Sacolle/fletcher-base?dir=original&ref=trace";
            inputs.nixpkgs.follows = "nixpkgs";
        };

        starvz.url = "github:schnorr/starvz";

        nix-gl-host = {
            url = "github:numtide/nix-gl-host";
            inputs.nixpkgs.follows = "nixpkgs";
        };

        # CUDA 12.2, for the machines that can not use CUDA 13 (same as the ideal-seg)
        nixpkgs24.url = "github:nixos/nixpkgs/1da52dd49a127ad74486b135898da2cef8c62665";
    };
    outputs = { self, nixpkgs, experiments, flake-utils, StarPU, star-fletcher-halo, fletcher-base, starvz, nix-gl-host, nixpkgs24 }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (system:
    let
        pkgs = import nixpkgs { inherit system; config.allowUnfree = true; };
        pkgs24 = import nixpkgs24 { inherit system; config.allowUnfree = true; };
        lib = pkgs.lib;

        mk-scratch-folder = name: "$SCRATCH/${name}/$HOSTNAME";
        mk-home-folder = name: "~/experimental-results/${name}/$HOSTNAME";

        nixglhost = "${nix-gl-host.defaultPackage.${system}}/bin/nixglhost";

        # GNU time around each run, it writes to stderr, so the line ends up at the end of the run's stdout file.
        # the peak memory shows if a killed run (exit 137) ran out of memory
        time-run = ''${pkgs.time}/bin/time -f "[halo-v2] %e s elapsed, %M KB max resident"'';

        # VAR=value pairs for the start of a command line
        env = attrs: lib.concatStringsSep " " (lib.mapAttrsToList (n: v: "${n}=${toString v}") attrs);

        # everything that changes between machines, the .csv files only have the design, the same for all of them.
        # volume: the largest that fits in one GPU (see ../halo/experiments.org), gpus: the GPU counts to run with.
        # CUDA 13 dropped Pascal (saude) and the driver of the cidia (545) only goes up to 12.3
        machines = {
            cidia = { arch = "sm_75"; cuda12 = true;  volume = 480; gpus = [ 1 2 ]; };
            saude = { arch = "sm_61"; cuda12 = true;  volume = 480; gpus = [ 1 2 ]; };
            tupi  = { arch = "sm_89"; cuda12 = false; volume = 672; gpus = [ 1 ]; };
            grace = { arch = "sm_89"; cuda12 = false; volume = 864; gpus = [ 1 ]; };
        };

        # nx = ny = nz of both programs: the volume less the absorption and the border (4) on each side
        mk-width = m: AbsorbSize: m.volume - 2 * (lib.toInt AbsorbSize + 4);

        # STARPU_CUDA_PIPELINE: how many tasks StarPU submits in advance to each GPU. Read at run time,
        # StarPU 1.4.12 accepts at most 4 (STARPU_MAX_PIPELINE), so no rebuild. One package per value
        pipelines = [ 2 4 ];

        cuda-options = m:
            if m.cuda12 then {
                cudaPackages = pkgs24.cudaPackages_12_2;
                stdenv = pkgs24.gcc12Stdenv;
            } else {
                cudaPackages = pkgs.cudaPackages_13_0;
                stdenv = pkgs.cudaPackages_13_0.backendStdenv;
            };

        # StarPU 1.4 needs a patch for CUDA 13 (cudaDeviceProp::computeMode was removed).
        # starpu.nix does its own changes in postPatch, so `patches` is applied normally. No tests, they fail on the aarch machines
        my-starpu = m: StarPU.packages.${system}.default.overrideAttrs (old: {
            doCheck = false;
        } // lib.optionalAttrs (!m.cuda12) {
            patches = (old.patches or []) ++ [ "${star-fletcher-halo}/patches/starpu-cuda13.patch" ];
        });

        # GPU only: the build has no CPU kernel, so the CPU workers only dump the volume.
        # star-fletcher.nix builds its StarPU with maxBuffers = 44 (interior block of a cube: 8 + 2 * 18).
        # The volumes do not fit in the scratch of some machines (864³ with an output every 5 steps is ~310 GB),
        # so both programs are patched to write every block back at the start of the file: the cost of writing
        # stays, but the disk only holds a block per CPU worker (star-fletcher) or one 64 MiB buffer (fletcher-base)
        mk-star-fletcher = m: trace: (star-fletcher-halo.packages.${system}.default.override ({
            StarPU = my-starpu m;
            enableCUDA = true;
            enableTrace = trace;
            disableCPUKernel = true;
            compileAsRelease = true;
            cuda_arch = m.arch;
        } // cuda-options m)).overrideAttrs (old: {
            patches = (old.patches or []) ++ [ ./star-fletcher-io-rewind.patch ];
        });

        # the starpu_fxt_tool used by starvz has to be from the StarPU that made the trace,
        # so it is the same override that star-fletcher.nix does with enableTrace.
        # starpu_fxt_tool writes the size of a transfer bigger than 4 GiB truncated to 32 bits in the start of
        # its link, and pj_dump refuses it (see ../halo/experiments.org). Only the conversion is wrong, the FxT file is
        # right, so the patch is only in the StarPU of starvz and the star-fletcher does not change.
        # Still needed: StarPU 1.4.12 and the upstream master read that size as `unsigned` (src/debug/traces/starpu_fxt.c)
        starvz-cmd = m:
          let
            starpu-trace = ((my-starpu m).override ({
                enableTrace = true;
                enableCUDA = true;
                compileAsRelease = true;
                maxBuffers = 44;
            } // cuda-options m)).overrideAttrs (old: {
                patches = (old.patches or []) ++ [ ./starpu-fxt-transfer-size.patch ];
            });
          in
          "${starvz.packages.${system}.starvzTools.override { StarPU = starpu-trace; }}/bin/starvz";

        preamble = { scratch-folder, home-folder, starpu-home }: ''
            mkdir -p ${scratch-folder}
            mkdir -p ${home-folder}
            # perf models are per machine and per binary, always start from scratch.
            # they go there with STARPU_PERF_MODEL_DIR: StarPU 1.4.12 reads XDG_CACHE_HOME before STARPU_HOME,
            # and np sets XDG_CACHE_HOME, so STARPU_HOME would be ignored
            rm -rf ${starpu-home}
            mkdir -p ${starpu-home}
            (nvidia-smi || true) | tee ${home-folder}/nvidia-smi.txt
            ${pkgs.util-linux}/bin/lscpu > ${home-folder}/lscpu.txt
        '';

        row-name = ngpu: row: "${toString ngpu}-${row.Schedulers}-${row.BX}-${row.BY}-${row.BZ}-${row.OutputTime}-${row.Blocks}";

        # main experiment, one package per machine, GPU count and pipeline, each pipeline with its own folder.
        # STARPU_NCPU is left to StarPU (every core not used by a CUDA worker): each CPU worker dumps to its own
        # O_DIRECT file, so more of them write the volume in parallel.
        # the volume files are deleted right after each run, the disk fills fast with the big volumes
        exp-halo-v2 = m: ngpu: pipeline: csv:
          let
            program = "${mk-star-fletcher m false}/bin/star-fletcher";
            experiment-name = "halo-v2-pipe${toString pipeline}";
            scratch-folder = mk-scratch-folder experiment-name;
            home-folder = mk-home-folder experiment-name;
            # one per GPU count, so the jobs of the same machine do not delete each other's models
            starpu-home = "${scratch-folder}/starpu-home-${toString ngpu}";
          in
          experiments.lib.mkExperiment {
            inherit pkgs;
            csvFile = csv;
            preamble = preamble { inherit scratch-folder home-folder starpu-home; };

            bashRunFn = {
                Schedulers, BX, BY, BZ, OutputTime, Blocks,
                AbsorbSize, TotalTime, TimeStep,
                ...
            }@row:
              let
                name = row-name ngpu row;
                stdout-file = "${scratch-folder}/stdout-${name}.out";
                width = toString (mk-width m AbsorbSize);
              in
              assert lib.assertMsg (lib.all (b: lib.mod m.volume (lib.toInt b) == 0) [ BX BY BZ ])
                "${BX}x${BY}x${BZ} does not divide the volume ${toString m.volume}";
              ''
                ${env {
                    STARPU_PERF_MODEL_DIR = starpu-home;
                    STARPU_NCUDA = ngpu;
                    STARPU_CUDA_PIPELINE = pipeline;
                    STARPU_SCHED = Schedulers;
                    STARPU_BUS_STATS = 1;
                    STARPU_WORKER_STATS = 1;
                    OUTPUT_FOLDER = scratch-folder;
                    OUTPUT_FILE = name;
                    ENABLE_IO = 1;
                }} \
                ${time-run} ${nixglhost} ${program} TTI ${width} ${width} ${width} \
                  ${AbsorbSize} 12.5 12.5 12.5 \
                  ${TimeStep} ${TotalTime} ${BX} ${BY} ${BZ} ${OutputTime} > ${stdout-file} 2>&1 \
                  || echo "[halo-v2] run ${name} failed with exit code $?" | tee -a ${stdout-file}
                rm -f ${scratch-folder}/out-${name}.meta ${scratch-folder}/out-${name}.rsf ${scratch-folder}/out-${name}.rsf@ \
                  ${scratch-folder}/out-${name}-w*.bin

                cat ${stdout-file}
                cp ${stdout-file} ${home-folder}
              '';
          };

        # same design as the main experiment without replications, with the FxT trace.
        # StarVZ phase 1 runs on the host right after each run: it turns the raw trace into parquet files,
        # that are much smaller, and the raw trace is deleted. If phase 1 fails the raw trace is kept in the scratch.
        # The folder of the run (stdout, phase1.log, parquet) is compressed, copied to the home and deleted
        trace-halo-v2 = m: ngpu: pipeline: csv:
          let
            program = "${mk-star-fletcher m true}/bin/star-fletcher";
            experiment-name = "trace-halo-v2-pipe${toString pipeline}";
            scratch-folder = mk-scratch-folder experiment-name;
            home-folder = mk-home-folder experiment-name;
            starpu-home = "${scratch-folder}/starpu-home-${toString ngpu}";
            starvz = starvz-cmd m;
          in
          experiments.lib.mkExperiment {
            inherit pkgs;
            csvFile = csv;
            preamble = preamble { inherit scratch-folder home-folder starpu-home; };

            bashRunFn = {
                Schedulers, BX, BY, BZ, OutputTime, Blocks,
                AbsorbSize, TotalTime, TimeStep,
                ...
            }@row:
              let
                name = row-name ngpu row;
                # one folder per run, starvz -1 reads every prof_file_* of a folder as a single execution
                trace-folder = "${scratch-folder}/${name}";
                stdout-file = "${trace-folder}/stdout-${name}.out";
                prof-name = "prof_file_${name}";
                archive = "${scratch-folder}/${name}.tar.gz";
                width = toString (mk-width m AbsorbSize);
              in
              assert lib.assertMsg (lib.all (b: lib.mod m.volume (lib.toInt b) == 0) [ BX BY BZ ])
                "${BX}x${BY}x${BZ} does not divide the volume ${toString m.volume}";
              ''
                mkdir -p ${trace-folder}
                ${env {
                    STARPU_PERF_MODEL_DIR = starpu-home;
                    STARPU_NCUDA = ngpu;
                    STARPU_CUDA_PIPELINE = pipeline;
                    STARPU_SCHED = Schedulers;
                    STARPU_BUS_STATS = 1;
                    STARPU_WORKER_STATS = 1;
                    OUTPUT_FOLDER = scratch-folder;
                    OUTPUT_FILE = name;
                    ENABLE_IO = 1;
                    STARPU_FXT_TRACE = 1;
                    STARPU_TRACE_BUFFER_SIZE = 4096;
                    STARPU_FXT_PREFIX = trace-folder;
                    STARPU_FXT_SUFFIX = prof-name;
                }} \
                ${time-run} ${nixglhost} ${program} TTI ${width} ${width} ${width} \
                  ${AbsorbSize} 12.5 12.5 12.5 \
                  ${TimeStep} ${TotalTime} ${BX} ${BY} ${BZ} ${OutputTime} > ${stdout-file} 2>&1 \
                  || echo "[halo-v2] run ${name} failed with exit code $?" | tee -a ${stdout-file}
                rm -f ${scratch-folder}/out-${name}.meta ${scratch-folder}/out-${name}.rsf ${scratch-folder}/out-${name}.rsf@ \
                  ${scratch-folder}/out-${name}-w*.bin

                cat ${stdout-file}

                if ${starvz} -1 ${trace-folder} > ${trace-folder}/phase1.log 2>&1; then
                    rm -f ${trace-folder}/${prof-name}_*
                    tar -czf ${archive} -C ${scratch-folder} ${name}
                    cp ${archive} ${home-folder}
                    rm -rf ${trace-folder} ${archive}
                else
                    echo "[halo-v2] starvz phase 1 failed for ${name}, keeping the raw trace in ${trace-folder}"
                    cp ${stdout-file} ${trace-folder}/phase1.log ${home-folder}
                fi
              '';
          };

        exp-fletcher-base-halo-v2 = m: csv:
          let
            # patched like the star-fletcher, see mk-star-fletcher
            my-fletcher-base = (fletcher-base.packages.${system}.default.override {
                cuda-arquitecture = m.arch;
            }).overrideAttrs (old: {
                patches = (old.patches or []) ++ [ ./fletcher-base-io-rewind.patch ];
            });
            program = "${my-fletcher-base}/bin/fletcher-base";
            experiment-name = "fletcher-base-halo-v2";
            scratch-folder = mk-scratch-folder experiment-name;
            home-folder = mk-home-folder experiment-name;
          in
          experiments.lib.mkExperiment {
            inherit pkgs;
            csvFile = csv;

            preamble = ''
                mkdir -p ${scratch-folder}
                mkdir -p ${home-folder}
                (nvidia-smi || true) | tee ${home-folder}/nvidia-smi.txt
            '';

            bashRunFn = { OutputTime, Blocks, AbsorbSize, TotalTime, TimeStep, ... }:
              let
                name = "${OutputTime}-${Blocks}";
                stdout-file = "${scratch-folder}/stdout-${name}.out";
                width = toString (mk-width m AbsorbSize);
              in
              ''
                ${env {
                    OUTPUT_FOLDER = scratch-folder;
                    OUTPUT_FILE = name;
                    ENABLE_IO = 1;
                }} \
                ${time-run} ${nixglhost} ${program} TTI ${width} ${width} ${width} \
                  ${AbsorbSize} 12.5 12.5 12.5 \
                  ${TimeStep} ${TotalTime} ${OutputTime} > ${stdout-file} 2>&1 \
                  || echo "[halo-v2] fletcher-base run ${name} failed with exit code $?" | tee -a ${stdout-file}
                rm -f ${scratch-folder}/${name}.rsf ${scratch-folder}/${name}.rsf@

                cat ${stdout-file}
                cp ${stdout-file} ${home-folder}
              '';
          };
    in
    {
        # exp-halo-v2-<machine>-<n>gpu-pipe<p> and trace-halo-v2-<machine>-<n>gpu-pipe<p> for every GPU count of the
        # machine and every pipeline, and exp-fletcher-base-halo-v2-<machine> (1 GPU)
        packages = lib.concatMapAttrs (name: m:
            lib.listToAttrs (lib.concatMap (ngpu: lib.concatMap (pipeline:
                let suffix = "${name}-${toString ngpu}gpu-pipe${toString pipeline}"; in [
                    (lib.nameValuePair "exp-halo-v2-${suffix}" (exp-halo-v2 m ngpu pipeline ./sf.csv))
                    (lib.nameValuePair "trace-halo-v2-${suffix}" (trace-halo-v2 m ngpu pipeline ./sf-trace.csv))
                ]) pipelines) m.gpus)
            // { "exp-fletcher-base-halo-v2-${name}" = exp-fletcher-base-halo-v2 m ./fb.csv; }
        ) machines;
    });
}
