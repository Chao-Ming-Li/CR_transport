#include "cross_section.hpp"
#include "nuclear_solver.hpp"

#include <algorithm>
#include <cmath>
#include <stdexcept>

#ifdef _OPENMP
#include <omp.h>
#endif

namespace cr_nuclear {

    Solver::Solver(const SpatialGrid &grid, const RgGrid &Rg, const Field2D &gas, const std::vector<cross_section::Isotope> &isotopes, double dt, double helium_enhancement)
        : nR_(grid.nR()), nz_(grid.nz()), nRg_(Rg.size()), count_(static_cast<int>(isotopes.size())), dt_(dt), gas_(gas),
          source_(grid, Rg), order_(count_), decay_(count_ * nRg_), destruction_(count_ * nRg_), transfers_(count_) {

        // s,d index the selected fields; id,daughter_id index the cross-section table.
        // A selected position need not equal the corresponding table index.
        for (int s = 0; s < count_; ++s) {
            const int id = static_cast<int>(cross_section::index(isotopes[s]));
            order_[s] = s;

            const cross_section::Nuclide &parent = cross_section::nuclide(isotopes[s]);
            // Cache beta*c*sigma for each parent bin; multiply by nH during evolution.
            for (int k = 0; k < nRg_; ++k) {
                const double p_per_nucleon = Rg.center(k) * parent.charge / parent.mass_number;
                const double mass = physical_constants::nucleon_rest_energy_GeV;
                const double beta = p_per_nucleon / std::sqrt(p_per_nucleon * p_per_nucleon + mass * mass);
                // Effective speed in cm/yr includes the optional helium enhancement.
                const double effective_speed = beta * physical_constants::speed_of_light_cm_s * physical_constants::seconds_per_year * helium_enhancement;
                if (isotopes[s] == cross_section::Isotope::Be10) {
                    constexpr double half_life_yr = 1.387e6; // Korschinek + Chmeleff (2010).
                    const double gamma = std::hypot(1.0, p_per_nucleon / mass);
                    decay_[s * nRg_ + k] = std::log(2.0) / (half_life_yr * gamma);
                }
                destruction_[s * nRg_ + k] = effective_speed * cross_section::sigma[id][id];

                // Map each parent interval to daughter rigidity at fixed energy/nucleon.
                for (int d = 0; d < count_; ++d) {
                    const int daughter_id = static_cast<int>(cross_section::index(isotopes[d]));
                    const bool decay = isotopes[s] == cross_section::Isotope::Be10 &&
                                       isotopes[d] == cross_section::Isotope::B10;
                    if (id == daughter_id || (!decay && cross_section::sigma[id][daughter_id] == 0.0))
                        continue;
                    const cross_section::Nuclide &daughter = cross_section::nuclide(isotopes[d]);
                    const double parent_A_over_Z = static_cast<double>(parent.mass_number) / parent.charge;
                    const double daughter_A_over_Z = static_cast<double>(daughter.mass_number) / daughter.charge;
                    const double alpha = daughter_A_over_Z / parent_A_over_Z;
                    const double mapped_lower = alpha * Rg.face(k);
                    const double mapped_upper = alpha * Rg.face(k + 1);
                    for (int l = 0; l < nRg_; ++l) {
                        const double overlap = std::min(mapped_upper, Rg.face(l + 1)) - std::max(mapped_lower, Rg.face(l));
                        if (overlap > 0.0) {
                            // q_d = q_p/alpha; overlap/width averages over the daughter bin.
                            // Only in-domain overlaps are retained, without renormalization.
                            const double rate = decay ? decay_[s * nRg_ + k] : effective_speed * cross_section::sigma[id][daughter_id];
                            transfers_[d].push_back({s, k, l, rate * overlap / (alpha * Rg.width(l)), decay});
                        }
                    }
                }
            }
        }

        // Fragmentation is triangular in table order. Move Be10 before B10
        // to include the decay parent in the same backward-Euler step.
        const auto rank = [](cross_section::Isotope isotope) {
            using cross_section::Isotope;
            if (isotope == Isotope::Be10) return cross_section::index(Isotope::B10);
            if (isotope == Isotope::B10) return cross_section::index(Isotope::Be10);
            return cross_section::index(isotope);
        };
        for (int s = 0; s < count_; ++s) {
            for (int t = s + 1; t < count_; ++t) {
                if (rank(isotopes[order_[t]]) < rank(isotopes[order_[s]]))
                    std::swap(order_[s], order_[t]);
            }
        }
    }

    void Solver::add_production(int daughter, const std::vector<Field3D> &density, Field3D &source) const {
        std::fill(source.data().begin(), source.data().end(), 0.0);
        for (const Transfer &transfer : transfers_[daughter]) {
            for (int i = 0; i < nR_; ++i) {
                for (int j = 0; j < nz_; ++j) {
                    source(transfer.daughter_bin, i, j) += (transfer.decay ? 1.0 : gas_(i, j)) * transfer.rate * density[transfer.parent](transfer.parent_bin, i, j);
                }
            }
        }
    }

    void Solver::calculate_terms(const std::vector<Field3D> &density, std::vector<Field3D> &production, std::vector<Field3D> &loss) const {
        for (int s = 0; s < count_; ++s) {
            add_production(s, density, production[s]);
            std::fill(loss[s].data().begin(), loss[s].data().end(), 0.0);
            for (int k = 0; k < nRg_; ++k) {
                for (int i = 0; i < nR_; ++i) {
                    for (int j = 0; j < nz_; ++j) {
                        loss[s](k, i, j) = (gas_(i, j) * destruction_[s * nRg_ + k] + decay_[s * nRg_ + k]) * density[s](k, i, j);
                    }
                }
            }
        }
    }

    void Solver::advance(std::vector<Field3D> &density) { advance(density, nullptr); }

    void Solver::advance_recording(std::vector<Field3D> &density, std::vector<Field3D> &production) {
        if (production.size() != density.size())
            throw std::invalid_argument("Nuclear production needs one field per species");
        advance(density, &production);
    }

    void Solver::advance_frozen(std::vector<Field3D> &density, const std::vector<Field3D> &production) const {
        if (production.size() != density.size())
            throw std::invalid_argument("Nuclear production needs one field per species");
        if (dt_ == 0.0)
            return;
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), nR_);
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int i = 0; i < nR_; ++i) {
            for (const int s : order_) {
                for (int k = 0; k < nRg_; ++k) {
                    for (int j = 0; j < nz_; ++j) {
                        const double rate = gas_(i, j) * destruction_[s * nRg_ + k] + decay_[s * nRg_ + k];
                        density[s](k, i, j) = (density[s](k, i, j) + dt_ * production[s](k, i, j)) / (1.0 + dt_ * rate);
                    }
                }
            }
        }
    }

    void Solver::advance(std::vector<Field3D> &density, std::vector<Field3D> *production) {
        if (dt_ == 0.0)
            return;
        // Each radial row advances its complete parent-to-daughter chain.
        // Neither the reaction nor the rigidity remap couples spatial cells.
#ifdef _OPENMP
        const int threads = std::min(omp_get_max_threads(), nR_);
        #pragma omp parallel for schedule(static) num_threads(threads) if(threads > 1)
#endif
        for (int i = 0; i < nR_; ++i) {
            for (const int s : order_) {
                Field3D &source = production ? (*production)[s] : source_;
                for (int k = 0; k < nRg_; ++k) {
                    for (int j = 0; j < nz_; ++j) {
                        source(k, i, j) = 0.0;
                    }
                }
                for (const Transfer &transfer : transfers_[s]) {
                    for (int j = 0; j < nz_; ++j) {
                        source(transfer.daughter_bin, i, j) += (transfer.decay ? 1.0 : gas_(i, j)) * transfer.rate * density[transfer.parent](transfer.parent_bin, i, j);
                    }
                }
                for (int k = 0; k < nRg_; ++k) {
                    for (int j = 0; j < nz_; ++j) {
                        const double rate = gas_(i, j) * destruction_[s * nRg_ + k] + decay_[s * nRg_ + k];
                        density[s](k, i, j) = (density[s](k, i, j) + dt_ * source(k, i, j)) / (1.0 + dt_ * rate);
                    }
                }
            }
        }
    }

    Solver::Tables Solver::tables() const {
        Tables t;
        t.nR = nR_;
        t.nz = nz_;
        t.nRg = nRg_;
        t.count = count_;
        t.dt = dt_;
        t.order = order_;
        t.destruction = destruction_;
        t.decay_rate = decay_;
        t.gas.resize(static_cast<std::size_t>(nR_) * nz_);
        for (int i = 0; i < nR_; ++i)
            for (int j = 0; j < nz_; ++j)
                t.gas[static_cast<std::size_t>(i) * nz_ + j] = gas_(i, j);
        // Group by daughter bin, keeping each bin's transfers in list order.
        t.offsets.assign(static_cast<std::size_t>(count_) * nRg_ + 1, 0);
        for (int d = 0; d < count_; ++d)
            for (const Transfer &transfer : transfers_[d])
                ++t.offsets[d * nRg_ + transfer.daughter_bin + 1];
        for (std::size_t b = 1; b < t.offsets.size(); ++b)
            t.offsets[b] += t.offsets[b - 1];
        const std::size_t total = t.offsets.back();
        t.parent.resize(total);
        t.parent_bin.resize(total);
        t.rate.resize(total);
        t.decay.resize(total);
        std::vector<int> next(t.offsets.begin(), t.offsets.end() - 1);
        for (int d = 0; d < count_; ++d) {
            for (const Transfer &transfer : transfers_[d]) {
                const int e = next[d * nRg_ + transfer.daughter_bin]++;
                t.parent[e] = transfer.parent;
                t.parent_bin[e] = transfer.parent_bin;
                t.rate[e] = transfer.rate;
                t.decay[e] = transfer.decay ? 1 : 0;
            }
        }
        return t;
    }

} // namespace cr_nuclear
