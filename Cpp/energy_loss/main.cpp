#include "cross_section.hpp"
#include "configuration.hpp"
#include "initialization.hpp"
#include "spatial_solver.hpp"
#include "momentum_solver.hpp"
#include "nuclear_solver.hpp"
#include "pp_solver.hpp"

#include <algorithm>
#include <cmath>
#include <filesystem>
#include <limits>
#include <iostream>
#include <string>
#include <stdexcept>
#include <vector>

int run_model(int argc, char **argv) {
    // 1. Read all run parameters from the configuration file and convert the physical units.
    if (argc > 2)
        throw std::runtime_error("Usage: cr_solver [model.cfg]");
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
    // Store the nonzero injection terms using the shared Field3D storage layout.
    struct SourceCell {
        std::size_t index;
        double profile;
    };
    std::vector<SourceCell> source_cells;
    for (int k = 0; k < source_profile.nrigidity(); ++k) {
        for (int i = 0; i < grid.nR(); ++i) {
            for (int j = 0; j < grid.nz(); ++j) {
                const double profile = source_profile(k, i, j);
                if (profile != 0.0)
                    source_cells.push_back({static_cast<std::size_t>(&source_profile(k, i, j) - source_profile.data().data()), profile});
            }
        }
    }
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
    cr_nuclear::Solver nuclear(grid, Rg, gas, isotopes, dt, helium_enhancement);
    // Nuclear reactions act every base step; with nuclear_interval > 1 the production
    // (the expensive part) is recomputed only every nuclear_interval steps, starting at
    // step 0, and the stored production is reused in between.
    const int nuc_interval = settings.nuclear_interval;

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

    // 5. Evolve: source -> diffusion -> advection -> momentum -> nuclear reactions.
    // Sequential splitting and nuclear backward Euler give first-order time accuracy.
    // Spatial ghosts are refreshed by spatial solvers.
    const bool evolve_advection = settings.wind_km_per_s != 0.0;
    const bool evolve_momentum = evolve_advection || vA != 0.0;
    const bool evolve_nuclear = mode != "proton";
    std::vector<Field3D> nuclear_production;
    if (evolve_nuclear && nuc_interval > 1)
        nuclear_production.assign(count, Field3D(grid, Rg));
    for (int step = 0; step < steps; ++step) {
        for (int s = 0; s < count; ++s) {
            double *values = density[s].data().data();
            for (const SourceCell &cell : source_cells) {
                values[cell.index] += dt * source_rate * source_weights[s] * cell.profile;
            }
            diffusion.advance(density[s]);
            if (evolve_advection && ((step + 1) % adv_interval == 0 || step + 1 == steps)) {
                auto &solver = (step + 1) % adv_interval == 0 ? advection : advection_tail;
                solver.advance(density[s]);
            }
            if (evolve_momentum && ((step + 1) % mom_interval == 0 || step + 1 == steps)) {
                auto &solver = (step + 1) % mom_interval == 0 ? momentum : momentum_tail;
                solver.advance(density[s]);
            }
        }
        if (evolve_nuclear) {
            if (nuc_interval == 1)
                nuclear.advance(density);
            else if (step % nuc_interval == 0)
                nuclear.advance_recording(density, nuclear_production);
            else
                nuclear.advance_frozen(density, nuclear_production);
        }
        if (pp && ((step + 1) % pp_interval == 0 || step + 1 == steps)) {
            auto &solver = (step + 1) % pp_interval == 0 || !pp_tail ? *pp : *pp_tail;
            solver.advance(density[proton - isotopes.begin()]);
        }
    }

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
