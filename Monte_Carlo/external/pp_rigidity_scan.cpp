#include "Pythia8/Pythia.h"
#include "../../Cpp/energy_loss/field.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>
#include <map>
#include <stdexcept>
#include <vector>

int main(int argc, char **argv) {
    try {
        if (argc != 3 && argc != 6)
            throw std::runtime_error("Usage: pp_rigidity_scan OUTPUT_DIRECTORY EVENTS_PER_BIN [BINS R_MIN_GV R_MAX_GV]");
        const std::filesystem::path output = argv[1];
        const int events = std::stoi(argv[2]);
        if (events <= 0) throw std::runtime_error("EVENTS_PER_BIN must be positive");
        const int bins = argc == 6 ? std::stoi(argv[3]) : 50;
        if (bins < 1 || bins >= std::numeric_limits<int>::max() - 2)
            throw std::runtime_error("Invalid BINS");
        const double lower = argc == 6 ? std::stod(argv[4]) : 10.0;
        const double upper = argc == 6 ? std::stod(argv[5]) : 1e6;
        const RgGrid grid = RgGrid::logarithmic(bins + 1, lower, upper);
        std::vector<double> faces;
        for (int k = 0; k <= bins; ++k) faces.push_back(grid.face(k));

        Pythia8::Pythia pythia;
        const double proton_mass = pythia.particleData.m0(2212);
        for (const char *setting : {
            "Beams:idA = 2212", "Beams:idB = 2212", "Beams:frameType = 2",
            "Beams:allowVariableEnergy = on", "SoftQCD:inelastic = on",
            "LowEnergyQCD:inelastic = on", "Random:setSeed = on",
            "Random:seed = 12345", "Next:numberShowInfo = 0",
            "Next:numberShowProcess = 0", "Next:numberShowEvent = 0"
        }) {
            if (!pythia.readString(setting)) throw std::runtime_error(setting);
        }
        pythia.settings.parm("Beams:eA", std::hypot(faces.back(), proton_mass));
        pythia.settings.parm("Beams:eB", proton_mass);
        if (!pythia.init()) throw std::runtime_error("Pythia initialization failed");

        std::filesystem::create_directories(output);
        std::ofstream summary(output / "summary.csv");
        std::ofstream kernel(output / "kernel.csv");
        std::ofstream channels(output / "channels.csv");
        std::ofstream solver_kernel(output / "solver_kernel.csv");
        solver_kernel << std::setprecision(17)
                      << "k,j,R_in_low_GV,R_in_high_GV,sigma_inel_mb,p_yield,n_yield\n";
        if (!summary || !kernel || !channels || !solver_kernel) throw std::runtime_error("Cannot open output tables");
        summary << std::setprecision(17)
                << "k,R_low_GV,R_high_GV,R_center_GV,T_GeV,sqrt_s_GeV,events,failed_attempts,"
                   "sigma_inel_mix_mb,mean_lead_T_GeV,mean_loss_GeV,loss_sem_GeV,no_lead\n";
        kernel << std::setprecision(17)
               << "k,j,lead_p,lead_n,p,n,pbar,nbar\n";
        channels << "k,process_code,count\n";
        // j = -1 and j = bins represent underflow and overflow.
        const auto output_slot = [&](double momentum) {
            return std::upper_bound(faces.begin(), faces.end(), momentum) - faces.begin();
        };
        for (int k = 0; k < bins; ++k) {
            const double rigidity = grid.center(k);
            const double energy = std::hypot(rigidity, proton_mass);
            const double kinetic = energy - proton_mass;
            const double ecm = std::sqrt(2.0 * proton_mass * (energy + proton_mass));
            if (!pythia.setKinematics(energy, proton_mass))
                throw std::runtime_error("Cannot set beams for bin " + std::to_string(k));
            std::vector<std::array<long long, 6>> counts(bins + 2);
            std::map<int, int> processes;
            int failed = 0, no_lead = 0;
            double lead_sum = 0.0, loss_mean = 0.0, loss_m2 = 0.0;
            for (int event = 0; event < events; ++event) {
                int attempts = 0;
                while (!pythia.next()) {
                    ++failed;
                    if (++attempts == 10)
                        throw std::runtime_error("Repeated event generation failure in bin " + std::to_string(k));
                }
                ++processes[pythia.info.code()];
                int lead_species = -1;
                std::size_t lead_slot = 0;
                double lead_kinetic = 0.0;
                for (const auto &particle : pythia.event) {
                    if (!particle.isFinal()) continue;
                    const int id = particle.id();
                    int species;
                    switch (id) {
                        case 2212: species = 0; break;
                        case 2112: species = 1; break;
                        case -2212: species = 2; break;
                        case -2112: species = 3; break;
                        default: continue;
                    }
                    // For neutrons this is momentum, equivalent to the rigidity
                    // of a unit-charge daughter inheriting the neutron momentum.
                    const auto slot = output_slot(particle.p().pAbs());
                    ++counts[slot][species + 2];
                    const double final_kinetic = particle.e() - particle.m();
                    if (species < 2 && (lead_species < 0 || final_kinetic > lead_kinetic)) {
                        lead_species = species;
                        lead_slot = slot;
                        lead_kinetic = final_kinetic;
                    }
                }
                if (lead_species < 0) {
                    ++no_lead;
                } else {
                    ++counts[lead_slot][lead_species];
                    lead_sum += lead_kinetic;
                    const double loss = kinetic - lead_kinetic;
                    const double delta = loss - loss_mean;
                    loss_mean += delta / (event + 1 - no_lead);
                    loss_m2 += delta * (loss - loss_mean);
                }
            }
            const int with_lead = events - no_lead;
            if (with_lead == 0) throw std::runtime_error("No leading nucleons in bin " + std::to_string(k));
            const double sigma = pythia.getSigmaTotal(ecm) - pythia.getSigmaPartial(ecm, 2);
            const double sem = with_lead > 1
                ? std::sqrt(loss_m2 / with_lead / (with_lead - 1)) : 0.0;
            summary << k << ',' << faces[k] << ',' << faces[k + 1] << ',' << rigidity
                    << ',' << kinetic << ',' << ecm << ',' << events << ',' << failed
                    << ',' << sigma << ',' << lead_sum / with_lead << ',' << loss_mean
                    << ',' << sem << ',' << no_lead << '\n';
            for (int slot = 0; slot < bins + 2; ++slot) {
                kernel << k << ',' << slot - 1;
                for (long long count : counts[slot]) kernel << ',' << double(count) / events;
                kernel << '\n';
            }
            if (!std::isfinite(sigma) || sigma <= 0.0)
                throw std::runtime_error("Invalid inelastic cross section in bin " + std::to_string(k));
            for (int j = 0; j <= k; ++j) {
                const auto &daughter = counts[j + 1];
                solver_kernel << k << ',' << j << ',' << faces[k] << ',' << faces[k + 1]
                              << ',' << sigma << ',' << double(daughter[2]) / events
                              << ',' << double(daughter[3]) / events << '\n';
            }
            for (const auto &[code, count] : processes)
                channels << k << ',' << code << ',' << count << '\n';
            std::cout << "Completed bin " << k + 1 << '/' << bins << std::endl;
        }
        summary.close();
        kernel.close();
        channels.close();
        solver_kernel.close();
        if (!summary || !kernel || !channels || !solver_kernel) throw std::runtime_error("Failed writing output tables");
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
