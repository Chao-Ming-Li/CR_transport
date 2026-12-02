// cr_solver_cuda: the flow of main.cpp with the time loop on the GPU (CUDA_PORT.md step 8).
// Same config file and same outputs (*.bin, resolved.cfg, settings.txt). Everything
// outside the time loop (config, grids, initialization, CFL checks, output) is main.cpp's
// host code, unchanged; the CPU solvers are built only to export their coefficient tables.
#include "cross_section.hpp"
#include "configuration.hpp"
#include "initialization.hpp"
#include "spatial_solver.hpp"
#include "momentum_solver.hpp"
#include "nuclear_solver.hpp"
#include "cuda/gpu_evolver.cuh"

#include <chrono>
#include <cstdlib>
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <string>
#include <stdexcept>

int run_model(int argc, char **argv) {
    // 1. Read all run parameters from the configuration file and convert the physical units.
    if (argc > 2)
        throw std::runtime_error("Usage: cr_solver_cuda [model.cfg]");
    const ModelParameters settings = read_model_parameters(argc == 2 ? argv[1] : "model.cfg");
    const std::string &mode = settings.mode;
    const int steps = settings.steps;
    const std::filesystem::path output_directory = settings.output_directory;
    const double dt = settings.dt_yr;
    const double D0 = settings.D0_cm2_per_s * physical_constants::seconds_per_year / (physical_constants::cm_per_kpc * physical_constants::cm_per_kpc);
    const double delta = settings.delta, vA = settings.vA_km_per_s;
    const double nH = settings.nH_cm3, helium_enhancement = settings.helium_enhancement;
    const double source_rate = settings.source_rate;
    const int nR = settings.nR, nz = settings.nz, nRg = settings.nRg;
    const double R_max = settings.R_max_kpc, z_max = settings.z_max_kpc;
    const double Rg_min = settings.Rg_min_GV, Rg_max = settings.Rg_max_GV;
    const cr_diffusion::DiffusionModel model(D0, delta, vA);

    // 2. Construct grids
    const SpatialGrid grid(AxisGrid::linear(nR, 0.0, R_max), AxisGrid::linear(nz, 0.0, z_max));
    const RgGrid Rg = RgGrid::logarithmic(nRg + 1, Rg_min, Rg_max);

    // 3. Select isotopes and their source weights.
    const std::vector<cross_section::Isotope> isotopes = select_isotopes(settings);
    const std::vector<double> &source_weights = settings.source_weights;

    // 4. Initialize zero density, the continuous source, gas and face velocities.
    const int count = static_cast<int>(isotopes.size());
    std::vector<Field3D> density(count, Field3D(grid, Rg));
    Field3D source_profile(grid, Rg);
    initialize_CR_source(source_profile, grid, Rg, settings.source_R_kpc, settings.source_z_kpc, settings.source_width_kpc, settings.source_index);
    Field2D gas(grid);
    initialize_gas(gas, nH, grid);
    Field2D vR(grid, Field2D::Location::RadialFace), vZ(grid, Field2D::Location::VerticalFace);
    initialize_wind_velocity(vR, vZ, settings.wind_km_per_s);

    const CFLNumbers cfl = calculate_cfl_numbers(settings, grid, Rg, vR, vZ, gas, model, isotopes);

    // The CPU solvers cache the coefficients that the GPU uploads. The final partial
    // advection step reuses the advection tables with a shorter dt (GpuEvolver).
    const int advection_interval = settings.advection_interval;
    const bool evolve_advection = settings.wind_km_per_s != 0.0;
    const bool evolve_momentum = evolve_advection || vA != 0.0;
    const bool evolve_nuclear = mode != "proton";
    const cr_advection::Solver advection(grid, vR, vZ, advection_interval * dt);
    const cr_diffusion::Solver diffusion(grid, Rg, model, dt);
    const cr_momentum::Solver momentum(grid, Rg, vR, vZ, model, dt, cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
    const cr_nuclear::Solver nuclear(grid, Rg, gas, isotopes, dt, helium_enhancement);

    // 5. Evolve on the GPU: source -> diffusion -> advection -> momentum -> nuclear reactions.
    const cr_cuda::GpuEvolver::Operators operators{diffusion, evolve_advection ? &advection : nullptr,
                                                   evolve_momentum ? &momentum : nullptr, evolve_nuclear ? &nuclear : nullptr};
    const auto setup_start = std::chrono::steady_clock::now();
    cr_cuda::GpuEvolver evolver(density, source_profile, source_weights, dt, source_rate, advection_interval, operators);
    // CR_CUDA_PROFILE=1: launch directly with a cudaEvent pair around every operator
    // (same result, bitwise) and print the device time per operator.
    const char *profile_env = std::getenv("CR_CUDA_PROFILE");
    const bool profile = profile_env && *profile_env && std::string(profile_env) != "0";
    const auto loop_start = std::chrono::steady_clock::now();
    cr_cuda::GpuEvolver::Profile p;
    if (profile)
        p = evolver.profile(steps);
    else
        evolver.run(steps);
    const auto loop_end = std::chrono::steady_clock::now();
    if (profile && p.steps > 0) {
        const double n = p.steps;
        std::printf("GPU device ms/step: source %.3f, diffusion %.3f, advection %.3f, momentum %.3f, nuclear %.3f, sum %.3f\n",
                    p.source / n, p.diffusion / n, p.advection / n, p.momentum / n, p.nuclear / n, p.total() / n);
    }
    evolver.download(density);
    const double setup_s = std::chrono::duration<double>(loop_start - setup_start).count();
    const double loop_s = std::chrono::duration<double>(loop_end - loop_start).count();
    std::printf("GPU: upload %.3f s, time loop %.3f s for %d steps (%.3f ms/step)\n", setup_s, loop_s, steps,
                steps > 0 ? 1e3 * loop_s / steps : 0.0);

    // 6. Write physical density distributions and run parameters.
    write_density_distributions(output_directory, isotopes, density);
    write_model_parameters(output_directory / "resolved.cfg", settings);
    write_run_parameters(output_directory / "settings.txt", settings, isotopes, D0, cfl);
    std::cout << "Completed " << count << " isotopes, t=" << steps * dt << " yr; distributions: " << output_directory << '\n';
    return 0;
}

int main(int argc, char **argv) {
    try {
        return run_model(argc, argv);
    } catch (const std::exception &error) {
        std::cerr << "Error: " << error.what() << '\n';
        return 1;
    }
}
