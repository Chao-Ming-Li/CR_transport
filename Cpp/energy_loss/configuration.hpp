#pragma once

#include "cross_section.hpp"
#include "field.hpp"
#include "initialization.hpp"

#include <filesystem>
#include <optional>
#include <string>
#include <vector>

// Runtime values are read from a complete configuration file; units are part of names.
struct ModelParameters {
    std::string mode;
    std::string output_directory;
    int steps;
    int advection_interval = 1;
    int momentum_interval = 1;
    int pp_interval = 0; // Base steps per pp update; defaults to momentum_interval.
    int nuclear_interval = 1; // Base steps per recomputation of the nuclear production.
    int nR;
    int nz;
    double R_growth = 1.03;
    double z_growth = 1.03;
    // Maximum cell width per axis in kpc; 0 leaves the geometric growth uncapped.
    double R_max_width_kpc = 1.0;
    double z_max_width_kpc = 1.0;
    // snap: end each axis on the even-count face nearest R_max_kpc / z_max_kpc
    // (within about one local cell width) without clipping a cell; R_max_kpc and
    // z_max_kpc are then overwritten with the actual boundaries.
    // clip: end exactly at R_max_kpc / z_max_kpc by shortening the final cell.
    std::string domain_boundary = "snap";
    // -1 merges cell pairs, +1 splits every cell in two: nested grids for convergence tests.
    int spatial_refinement = 0;
    int nRg;
    double dt_yr;
    std::optional<double> total_time_yr;
    double R_max_kpc;
    double z_max_kpc;
    double Rg_min_GV;
    double Rg_max_GV;
    double D0_cm2_per_s;
    double delta;
    double vA_km_per_s;
    double nH_cm3;
    std::string gas_profile = "uniform";
    bool cgm = false;
    bool local_bubble = false;
    double helium_enhancement;
    std::string pp_loss_model = "off";
    std::string pp_kernel_file; // Required for the discrete model.
    double source_rate;
    double wind_km_per_s;
    std::string wind_profile = "z_constant";
    double wind_reference_kpc = 0.5;
    double wind_half_angle_deg = 5.0;
    double source_R_kpc;
    double source_z_kpc;
    double source_width_kpc;
    double source_index;
    double source_cutoff_GV = 0.0; // Zero disables the exponential cutoff.
    std::string source_profile = "gaussian";
    std::vector<double> source_weights;
};

// Dimensionless dt times the maximum discrete outgoing/diagonal loss rate.
struct CFLNumbers {
    double advection = 0.0;
    double advection_limit = 0.5; // Conservative PLM + SSPRK2 bound used for the spatial grid.
    double spatial_diffusion_R = 0.0;
    double spatial_diffusion_z = 0.0;
    double spatial_diffusion = 0.0;
    double momentum_diffusion = 0.0;
    double adiabatic = 0.0;
    double momentum = 0.0; // Combined adiabatic and rigidity-diffusion diagonal rate.
    double nuclear_loss = 0.0;
    double pp_loss = 0.0; // Maximum scheduled collision optical depth (discrete) or unreconstructed drift number (continuous).
};

CFLNumbers calculate_cfl_numbers(const ModelParameters &p, const SpatialGrid &grid, const RgGrid &Rg,
                                const Field2D &vR, const Field2D &vZ, const Field2D &gas,
                                const cr_diffusion::DiffusionModel &model, const std::vector<cross_section::Isotope> &isotopes, bool enforce_advection_limit = true);

ModelParameters read_model_parameters(const std::filesystem::path &path);
void validate_model_parameters(const ModelParameters &p);
std::vector<cross_section::Isotope> select_isotopes(const ModelParameters &p);
void write_model_parameters(const std::filesystem::path &path, const ModelParameters &p);
void write_run_parameters(const std::filesystem::path &path, const ModelParameters &p, const std::vector<cross_section::Isotope> &isotopes, double D0, const CFLNumbers &cfl);

// Raw native double values in [rigidity][R][z] order, z contiguous; physical cells only.
void write_density_distributions(const std::filesystem::path &directory, const std::vector<cross_section::Isotope> &isotopes, const std::vector<Field3D> &density);
// Writes R_faces.bin (nR+1 values) and z_faces.bin (nz+1 values), raw float64 in kpc.
void write_grid_faces(const std::filesystem::path &directory, const SpatialGrid &grid);
