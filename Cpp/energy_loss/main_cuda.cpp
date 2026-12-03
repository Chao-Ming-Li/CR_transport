// cr_solver_cuda: the flow of main.cpp with the time loop on the GPU (CUDA_PORT.md step 8,
// CUDA_PORT_CODEX.md step C9). Same config file and same outputs (*.bin, grid faces,
// resolved.cfg, settings.txt). Everything outside the time loop (config, nested grids,
// automatic dt, initialization, CFL checks, pp setup, output) is main.cpp's host code,
// unchanged; the CPU solvers are built only to export their coefficient tables.
#include "cross_section.hpp"
#include "configuration.hpp"
#include "initialization.hpp"
#include "spatial_solver.hpp"
#include "momentum_solver.hpp"
#include "nuclear_solver.hpp"
#include "pp_solver.hpp"
#include "cuda/gpu_evolver.cuh"

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cmath>
#include <filesystem>
#include <limits>
#include <optional>
#include <iostream>
#include <string>
#include <stdexcept>
#include <vector>

int run_model(int argc, char **argv) {
    // 1. Read all run parameters from the configuration file and convert the physical units.
    if (argc > 2)
        throw std::runtime_error("Usage: cr_solver_cuda [model.cfg]");
    const std::filesystem::path config_path = argc == 2 ? argv[1] : "model.cfg";
    ModelParameters settings = read_model_parameters(config_path);
    const std::string &mode = settings.mode;
    const std::filesystem::path output_directory = settings.output_directory;
    const double D0 = settings.D0_cm2_per_s * physical_constants::seconds_per_year / (physical_constants::cm_per_kpc * physical_constants::cm_per_kpc);
    const double delta = settings.delta, vA = settings.vA_km_per_s;
    const double nH = settings.nH_cm3, helium_enhancement = settings.helium_enhancement;
    const double source_rate = settings.source_rate;
    const int nRg = settings.nRg;
    const double R_max = settings.R_max_kpc, z_max = settings.z_max_kpc;
    const double Rg_min = settings.Rg_min_GV, Rg_max = settings.Rg_max_GV;
    const cr_diffusion::DiffusionModel model(D0, delta, vA);

    // 2. Construct grids
    // spatial_refinement -1 keeps every other face and +1 inserts cell midpoints, so the
    // coarse/base/fine grids nest exactly (each coarse cell is 2x2 fine cells).
    auto nested = [&](const AxisGrid &base) {
        std::vector<double> faces;
        if (settings.spatial_refinement < 0) {
            if (base.size() % 2 != 0)
                throw std::runtime_error("spatial_refinement = -1 needs an even number of base cells");
            for (int i = 0; i <= base.size(); i += 2) faces.push_back(base.face(i));
        } else {
            for (int i = 0; i < base.size(); ++i) {
                faces.push_back(base.face(i));
                if (settings.spatial_refinement > 0) faces.push_back(0.5 * (base.face(i) + base.face(i + 1)));
            }
            faces.push_back(base.face(base.size()));
        }
        return AxisGrid::from_faces(std::move(faces));
    };
    // A zero maximum width leaves that axis purely geometric up to the boundary.
    const auto max_width = [](double width) {
        return width > 0.0 ? width : std::numeric_limits<double>::infinity();
    };
    const auto base_axis = [&](double upper, double first_width, double width_cap, double growth) {
        return settings.domain_boundary == "clip"
            ? AxisGrid::geometric_capped(0.0, upper, first_width, max_width(width_cap), growth)
            : AxisGrid::geometric_snapped(0.0, upper, first_width, max_width(width_cap), growth);
    };
    const SpatialGrid grid(nested(base_axis(R_max, 0.050, settings.R_max_width_kpc, settings.R_growth)),
                           nested(base_axis(z_max, 0.020, settings.z_max_width_kpc, settings.z_growth)));
    settings.nR = grid.nR();
    settings.nz = grid.nz();
    // Record the actual boundaries; snapping them again reproduces the same grid.
    settings.R_max_kpc = grid.R().face(grid.nR());
    settings.z_max_kpc = grid.z().face(grid.nz());
    const RgGrid Rg = RgGrid::logarithmic(nRg + 1, Rg_min, Rg_max);
    
    // 3. Select isotopes and their source weights.
    const std::vector<cross_section::Isotope> isotopes = select_isotopes(settings);
    const std::vector<double> &source_weights = settings.source_weights;

    // 4. Initialize zero density, the continuous source, gas and face velocities.
    const int count = static_cast<int>(isotopes.size());
    std::vector<Field3D> density(count, Field3D(grid, Rg));
    Field3D source_profile(grid, Rg);
    initialize_CR_source(source_profile, grid, Rg, settings.source_R_kpc, settings.source_z_kpc, settings.source_width_kpc, settings.source_index,
                         settings.source_profile, settings.source_cutoff_GV);
    // DeviceSource keeps the nonzero injection terms of source_profile (main.cpp: source_cells).
    Field2D gas(grid);
    initialize_gas(gas, nH, grid, settings.gas_profile, settings.cgm, settings.local_bubble);
    Field2D vR(grid, Field2D::Location::RadialFace), vZ(grid, Field2D::Location::VerticalFace);
    initialize_wind_velocity(vR, vZ, grid, settings.wind_km_per_s, settings.wind_profile,
                             settings.wind_reference_kpc, settings.wind_half_angle_deg);

    if (settings.total_time_yr) {
        const double requested_dt = settings.dt_yr;
        settings.dt_yr = 1.0;
        const auto rates = calculate_cfl_numbers(settings, grid, Rg, vR, vZ, gas, model, isotopes, false);
        // Use the explicit advection limit and a sufficient CN positivity bound.
        const double inverse_limit = std::max({rates.advection * settings.advection_interval / rates.advection_limit,
            rates.spatial_diffusion_R / 2.0, rates.spatial_diffusion_z / 2.0,
            rates.momentum_diffusion / 2.0});
        const double required_steps = std::ceil(requested_dt > 0.0
            ? *settings.total_time_yr / requested_dt
            : *settings.total_time_yr * inverse_limit / 0.9);
        if (!std::isfinite(required_steps) || required_steps > std::numeric_limits<int>::max())
            throw std::runtime_error("Automatic timestep requires too many steps");
        settings.steps = std::max(1, static_cast<int>(required_steps));
        settings.dt_yr = *settings.total_time_yr / settings.steps;
    }
    const int steps = settings.steps;
    const double dt = settings.dt_yr;
    CFLNumbers cfl = calculate_cfl_numbers(settings, grid, Rg, vR, vZ, gas, model, isotopes);

    // Cache the fixed grids, coefficients and timestep in each solver.
    const int adv_interval = settings.advection_interval;
    const int mom_interval = settings.momentum_interval;
    if (cfl.advection * std::min(steps, adv_interval) > cfl.advection_limit)
        throw std::runtime_error("Scheduled advection step exceeds CFL limit; reduce dt_yr or advection_interval");
    cr_advection::Solver advection(grid, vR, vZ, dt * std::min(steps, adv_interval));
    cr_advection::Solver advection_tail(grid, vR, vZ, dt * (steps % adv_interval));
    cr_diffusion::Solver diffusion(grid, Rg, model, dt);
    cr_momentum::Solver momentum(grid, Rg, vR, vZ, model, dt * std::min(steps, mom_interval),
                                 cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
    cr_momentum::Solver momentum_tail(grid, Rg, vR, vZ, model, dt * (steps % mom_interval),
                                      cr_momentum::Boundary::Outflow, cr_momentum::Boundary::Outflow);
    // Nuclear reactions run every nuclear_interval base steps with a tail step at the end, like pp.
    const int nuc_interval = settings.nuclear_interval;
    cr_nuclear::Solver nuclear(grid, Rg, gas, isotopes, dt * std::min(steps, nuc_interval), helium_enhancement);
    std::optional<cr_nuclear::Solver> nuclear_tail;
    if (mode != "proton" && steps > nuc_interval && steps % nuc_interval != 0)
        nuclear_tail.emplace(grid, Rg, gas, isotopes, dt * (steps % nuc_interval), helium_enhancement);

    // pp runs every pp_interval base steps with a tail step at the end, like momentum.
    const int pp_interval = settings.pp_interval;
    std::optional<cr_pp::Solver> pp, pp_tail;
    const auto proton = std::find(isotopes.begin(), isotopes.end(), cross_section::Isotope::Proton);
    if (settings.pp_loss_model != "off") {
        if (proton == isotopes.end())
            throw std::runtime_error("pp_loss_model requires a proton species");
        const bool discrete = settings.pp_loss_model == "discrete";
        if (discrete)
            settings.pp_kernel_file = std::filesystem::absolute(
                config_path.parent_path() / settings.pp_kernel_file).lexically_normal().string();
        const auto initialize_pp = [&](std::optional<cr_pp::Solver> &solver, double duration) {
            if (discrete)
                solver.emplace(Rg, gas, duration, settings.pp_kernel_file);
            else
                solver.emplace(Rg, gas, duration);
        };
        initialize_pp(pp, dt * std::min(steps, pp_interval));
        if (steps > pp_interval && steps % pp_interval != 0)
            initialize_pp(pp_tail, dt * (steps % pp_interval));
        cfl.pp_loss = pp->max_loss();
    }

    // 5. Evolve on the GPU: source -> diffusion -> advection -> momentum -> nuclear -> pp,
    // with main.cpp's intervals and tail steps (GpuEvolver).
    const bool evolve_advection = settings.wind_km_per_s != 0.0;
    const bool evolve_momentum = evolve_advection || vA != 0.0;
    const bool evolve_nuclear = mode != "proton";
    cr_cuda::GpuEvolver::Operators operators{diffusion};
    if (evolve_advection) {
        operators.advection = &advection;
        operators.advection_tail = &advection_tail;
    }
    if (evolve_momentum) {
        operators.momentum = &momentum;
        operators.momentum_tail = &momentum_tail;
    }
    if (evolve_nuclear) {
        operators.nuclear = &nuclear;
        operators.nuclear_tail = nuclear_tail ? &*nuclear_tail : nullptr;
    }
    if (pp) {
        operators.pp = &*pp;
        operators.pp_tail = pp_tail ? &*pp_tail : nullptr;
        operators.proton = static_cast<int>(proton - isotopes.begin());
    }
    const cr_cuda::GpuEvolver::Schedule schedule{steps, adv_interval, mom_interval, pp_interval, nuc_interval};
    const auto setup_start = std::chrono::steady_clock::now();
    cr_cuda::GpuEvolver evolver(density, source_profile, source_weights, dt, source_rate, schedule, operators);
    // CR_CUDA_PROFILE=1: launch directly with a cudaEvent pair around every operator
    // (same result, bitwise) and print the device time per operator.
    const char *profile_env = std::getenv("CR_CUDA_PROFILE");
    const bool profile = profile_env && *profile_env && std::string(profile_env) != "0";
    const auto loop_start = std::chrono::steady_clock::now();
    cr_cuda::GpuEvolver::Profile p;
    if (profile)
        p = evolver.profile();
    else
        evolver.run();
    const auto loop_end = std::chrono::steady_clock::now();
    if (profile && p.steps > 0) {
        const double n = p.steps;
        std::printf("GPU device ms/step: source %.3f, diffusion %.3f, advection %.3f, momentum %.3f, nuclear %.3f, pp %.3f, sum %.3f\n",
                    p.source / n, p.diffusion / n, p.advection / n, p.momentum / n, p.nuclear / n, p.pp / n, p.total() / n);
    }
    evolver.download(density);
    const double setup_s = std::chrono::duration<double>(loop_start - setup_start).count();
    const double loop_s = std::chrono::duration<double>(loop_end - loop_start).count();
    std::printf("GPU: upload %.3f s, time loop %.3f s for %d steps (%.3f ms/step)\n", setup_s, loop_s, steps,
                steps > 0 ? 1e3 * loop_s / steps : 0.0);

    // 6. Write physical density distributions and run parameters.
    write_density_distributions(output_directory, isotopes, density);
    write_grid_faces(output_directory, grid);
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
