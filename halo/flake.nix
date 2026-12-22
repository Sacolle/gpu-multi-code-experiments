{
    description = "Flake para o experimento do star-fletcher com troca de halo (branch halo), uma e várias GPUs.";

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
            url = "github:Sacolle/fletcher-base?dir=original";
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

        # VAR=value pairs for the start of a command line
        env = attrs: lib.concatStringsSep " " (lib.mapAttrsToList (n: v: "${n}=${toString v}") attrs);

        # CUDA 13 dropped Pascal (saude) and the driver of the cidia (545) only goes up to 12.3
        machines = {
            cidia = { arch = "sm_75"; cuda12 = true; };
            saude = { arch = "sm_61"; cuda12 = true; };
            tupi  = { arch = "sm_89"; cuda12 = false; };
            grace = { arch = "sm_89"; cuda12 = false; };
        };

        cuda-options = m:
            if m.cuda12 then {
                cudaPackages = pkgs24.cudaPackages_12_2;
                stdenv = pkgs24.gcc12Stdenv;
            } else {
                cudaPackages = pkgs.cudaPackages_13_0;
                stdenv = pkgs.cudaPackages_13_0.backendStdenv;
            };

        # StarPU 1.4 needs a patch for CUDA 13 (cudaDeviceProp::computeMode was removed).
        # starpu.nix overrides patchPhase, so `patches` would be ignored. No tests, they fail on the aarch machines
        my-starpu = m: StarPU.packages.${system}.default.overrideAttrs (old: {
            doCheck = false;
        } // lib.optionalAttrs (!m.cuda12) {
            patchPhase = "patch -p1 < ${star-fletcher-halo}/patches/starpu-cuda13.patch\n" + old.patchPhase;
        });

        # GPU only: the dump is the only CPU task, so STARPU_NCPU=1 is enough.
        # star-fletcher.nix builds its StarPU with maxBuffers = 44 (interior block of a cube: 8 + 2 * 18)
        mk-star-fletcher = m: trace: star-fletcher-halo.packages.${system}.default.override ({
            StarPU = my-starpu m;
            enableCUDA = true;
            enableTrace = trace;
            disableCPUKernel = true;
            compileAsRelease = true;
            cuda_arch = m.arch;
        } // cuda-options m);

        # the starpu_fxt_tool used by starvz has to be from the StarPU that made the trace,
        # so it is the same override that star-fletcher.nix does with enableTrace.
        # starpu_fxt_tool writes the size of a transfer bigger than 4 GiB truncated to 32 bits in the start of
        # its link, and pj_dump refuses it (see experiments.org). Only the conversion is wrong, the FxT file is
        # right, so the patch is only in the StarPU of starvz and the star-fletcher does not change
        starvz-cmd = m:
          let
            starpu-trace = ((my-starpu m).override ({
                enableTrace = true;
                enableCUDA = true;
                compileAsRelease = true;
                maxBuffers = 44;
            } // cuda-options m)).overrideAttrs (old: {
                patchPhase = "patch -p1 < ${./starpu-fxt-transfer-size.patch}\n" + old.patchPhase;
            });
          in
          "${starvz.packages.${system}.starvzTools.override { StarPU = starpu-trace; }}/bin/starvz";

        preamble = { scratch-folder, home-folder, starpu-home }: ''
            mkdir -p ${scratch-folder}
            mkdir -p ${home-folder}
            # perf models are per machine and per binary, always start from scratch
            rm -rf ${starpu-home}
            mkdir -p ${starpu-home}
            (nvidia-smi || true) | tee ${home-folder}/nvidia-smi.txt
            ${pkgs.util-linux}/bin/lscpu > ${home-folder}/lscpu.txt
        '';

        # one run of the star-fletcher, the stdout goes to `stdout-file`.
        # the volume files (IO) are deleted right after, the disk fills fast with the big volumes
        run-star-fletcher = { program, scratch-folder, starpu-home, name, stdout-file, extraEnv ? {}, row }: ''
            ${env ({
                LC_ALL = "C";
                STARPU_HOME = starpu-home;
                STARPU_NCPU = 1;
                STARPU_NCUDA = row.NGPU;
                STARPU_SCHED = row.Schedulers;
                STARPU_BUS_STATS = 1;
                STARPU_WORKER_STATS = 1;
                CUDA_THREAD_X = row.ThreadX;
                CUDA_THREAD_Y = row.ThreadY;
                CUDA_THREAD_Z = row.ThreadZ;
                OUTPUT_FOLDER = scratch-folder;
                OUTPUT_FILE = name;
                ENABLE_IO = row.WithIO;
            } // extraEnv)} \
            ${nixglhost} ${program} TTI ${row.Width} ${row.Width} ${row.Width} \
              ${row.AbsorbSize} 12.5 12.5 12.5 \
              ${row.TimeStep} ${row.TotalTime} ${row.BX} ${row.BY} ${row.BZ} ${row.OutputTime} > ${stdout-file} 2>&1 \
              || echo "[halo] run ${name} failed with exit code $?" | tee -a ${stdout-file}
            rm -f ${scratch-folder}/out-${name}.rsf ${scratch-folder}/out-${name}.rsf@
        '';

        # The perf models are history based and per footprint, and every decomposition has its own footprints.
        # Before the first run of each (NGPU, decomposition, IO) there is a run that is discarded, with the
        # models calibrated by it the measured runs are stable (STARPU_CALIBRATE is left unset)
        warmup = { starpu-home, row, run }:
          let
            marker = "${starpu-home}/warm-${row.NGPU}-${row.BX}-${row.BY}-${row.BZ}-${row.WithIO}";
          in
          ''
            if [ ! -e ${marker} ]; then
                ${run}
                touch ${marker}
            fi
          '';

        row-name = row: "${row.NGPU}-${row.Schedulers}-${row.BX}-${row.BY}-${row.BZ}-${row.WithIO}-${row.Blocks}";

        # main experiment (no IO) and the IO experiment, same binary, one experiment folder each
        exp-halo = experiment-name: m: csv:
          let
            program = "${mk-star-fletcher m false}/bin/star-fletcher";
            scratch-folder = mk-scratch-folder experiment-name;
            home-folder = mk-home-folder experiment-name;
            starpu-home = "${scratch-folder}/starpu-home";
          in
          experiments.lib.mkExperiment {
            inherit pkgs;
            csvFile = csv;
            preamble = preamble { inherit scratch-folder home-folder starpu-home; };

            bashRunFn = {
                NGPU, Schedulers, BX, BY, BZ, WithIO, Blocks,
                Width, AbsorbSize, TotalTime, TimeStep, OutputTime,
                ThreadX, ThreadY, ThreadZ,
                ...
            }@row:
              let
                name = row-name row;
                stdout-file = "${scratch-folder}/stdout-${name}.out";
                warmup-file = "${scratch-folder}/warmup-${name}.out";
              in
              ''
                ${warmup {
                    inherit starpu-home row;
                    run = ''
                        ${run-star-fletcher {
                            inherit program scratch-folder starpu-home row;
                            name = "warmup-${name}";
                            stdout-file = warmup-file;
                        }}
                        cp ${warmup-file} ${home-folder}
                    '';
                }}

                ${run-star-fletcher {
                    inherit program scratch-folder starpu-home name stdout-file row;
                }}
                cat ${stdout-file}
                cp ${stdout-file} ${home-folder}
              '';
          };

        # same design as the main experiment without replications, with the FxT trace.
        # StarVZ phase 1 runs on the host right after each run: it turns the raw trace into parquet files,
        # that are much smaller, and the raw trace is deleted. If phase 1 fails the raw trace is kept in the scratch.
        # The folder of the run (stdout, phase1.log, parquet) is compressed, copied to the home and deleted
        trace-halo = m: csv:
          let
            program = "${mk-star-fletcher m true}/bin/star-fletcher";
            experiment-name = "trace-halo";
            scratch-folder = mk-scratch-folder experiment-name;
            home-folder = mk-home-folder experiment-name;
            starpu-home = "${scratch-folder}/starpu-home";
            starvz = starvz-cmd m;
          in
          experiments.lib.mkExperiment {
            inherit pkgs;
            csvFile = csv;
            preamble = preamble { inherit scratch-folder home-folder starpu-home; };

            bashRunFn = {
                NGPU, Schedulers, BX, BY, BZ, WithIO, Blocks,
                Width, AbsorbSize, TotalTime, TimeStep, OutputTime,
                ThreadX, ThreadY, ThreadZ,
                ...
            }@row:
              let
                name = row-name row;
                # one folder per run, starvz -1 reads every prof_file_* of a folder as a single execution
                trace-folder = "${scratch-folder}/${name}";
                stdout-file = "${trace-folder}/stdout-${name}.out";
                prof-name = "prof_file_${name}";
                archive = "${scratch-folder}/${name}.tar.gz";
              in
              ''
                ${warmup {
                    inherit starpu-home row;
                    run = run-star-fletcher {
                        inherit program scratch-folder starpu-home row;
                        name = "warmup-${name}";
                        stdout-file = "${scratch-folder}/warmup-${name}.out";
                        extraEnv = { STARPU_FXT_TRACE = 0; };
                    };
                }}

                mkdir -p ${trace-folder}
                ${run-star-fletcher {
                    inherit program scratch-folder starpu-home name stdout-file row;
                    extraEnv = {
                        STARPU_FXT_TRACE = 1;
                        STARPU_TRACE_BUFFER_SIZE = 4096;
                        STARPU_FXT_PREFIX = trace-folder;
                        STARPU_FXT_SUFFIX = prof-name;
                    };
                }}
                cat ${stdout-file}

                if ${starvz} -1 ${trace-folder} > ${trace-folder}/phase1.log 2>&1; then
                    rm -f ${trace-folder}/${prof-name}_*
                    tar -czf ${archive} -C ${scratch-folder} ${name}
                    cp ${archive} ${home-folder}
                    rm -rf ${trace-folder} ${archive}
                else
                    echo "[halo] starvz phase 1 failed for ${name}, keeping the raw trace in ${trace-folder}"
                    cp ${stdout-file} ${trace-folder}/phase1.log ${home-folder}
                fi
              '';
          };

        exp-fletcher-base-halo = m: csv:
          let
            my-fletcher-base = fletcher-base.packages.${system}.default.override {
                cuda-arquitecture = m.arch;
            };
            program = "${my-fletcher-base}/bin/fletcher-base";
            experiment-name = "fletcher-base-halo";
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

            bashRunFn = { WithIO, Blocks, Width, AbsorbSize, TotalTime, TimeStep, OutputTime, ... }:
              let
                name = "${WithIO}-${Blocks}";
                stdout-file = "${scratch-folder}/stdout-${name}.out";
              in
              ''
                ${env {
                    LC_ALL = "C";
                    OUTPUT_FOLDER = scratch-folder;
                    OUTPUT_FILE = name;
                    ENABLE_IO = WithIO;
                }} \
                ${nixglhost} ${program} TTI ${Width} ${Width} ${Width} \
                  ${AbsorbSize} 12.5 12.5 12.5 \
                  ${TimeStep} ${TotalTime} ${OutputTime} > ${stdout-file} 2>&1 \
                  || echo "[halo] fletcher-base run ${name} failed with exit code $?" | tee -a ${stdout-file}
                rm -f ${scratch-folder}/${name}.rsf ${scratch-folder}/${name}.rsf@

                cat ${stdout-file}
                cp ${stdout-file} ${home-folder}
              '';
          };
    in
    {
        # exp-halo-<machine>, exp-halo-io-<machine>, exp-fletcher-base-halo-<machine> and trace-halo-<machine>
        packages = lib.concatMapAttrs (name: m: {
            "exp-halo-${name}" = exp-halo "halo" m (./. + "/halo-${name}.csv");
            "exp-halo-io-${name}" = exp-halo "halo-io" m (./. + "/halo-io-${name}.csv");
            "exp-fletcher-base-halo-${name}" = exp-fletcher-base-halo m (./. + "/base-halo-${name}.csv");
            "trace-halo-${name}" = trace-halo m (./. + "/trace-${name}.csv");
        }) machines;
    });
}
