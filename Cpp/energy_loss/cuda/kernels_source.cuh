#pragma once
// Continuous source injection on the device (CUDA_PORT.md step 3, CUDA_PORT_CODEX.md step C3).
// CPU reference (codex main.cpp, once per step and species, only the physical
// cells whose profile is nonzero, listed once before the time loop):
//   if (profile != 0.0) density[s](k, i, j) += dt * source_rate * source_weights[s] * profile;
// Skipping matters bitwise: adding 0.0 would turn a -0.0 density into +0.0.
// The per-species factor (dt * source_rate) * source_weights[s] is formed on the
// host with the same association, so the device adds factor[s] * profile with
// one rounded multiply and one rounded add. FMA contraction is disabled
// explicitly (__dmul_rn / __dadd_rn), matching a host build without contraction.

#include "cuda_check.cuh"
#include "device_state.cuh"

#include <stdexcept>
#include <vector>

namespace cr_cuda {

    // Kernel-side view: the nonzero profile cells, listed once in storage order as in
    // codex main.cpp (C11; was the dense profile, scanned every step). index is the
    // offset in the single-species Field3D layout (ghosts included, same plane/row
    // strides as StateView); factor has one entry per species.
    struct SourceView {
        const unsigned *index;
        const double *value;
        const double *factor;
        unsigned cells;
    };

    class DeviceSource {
    public:
        // factor[s] = dt * source_rate * weights[s], as on the host.
        DeviceSource(const Field3D &profile, const std::vector<double> &weights, double dt, double source_rate)
            : nrigidity_(profile.nrigidity()), nR_(profile.nR()), nz_(profile.nz()),
              species_(static_cast<int>(weights.size())) {
            if (weights.empty()) throw std::invalid_argument("DeviceSource needs at least one species weight");
            if (profile.data().size() >= (std::size_t{1} << 32))
                throw std::invalid_argument("DeviceSource profile too large for 32-bit offsets");
            std::vector<unsigned> index;
            std::vector<double> value;
            for (int k = 0; k < profile.nrigidity(); ++k)
                for (int i = 0; i < profile.nR(); ++i)
                    for (int j = 0; j < profile.nz(); ++j) {
                        const double x = profile(k, i, j);
                        if (x != 0.0) {
                            index.push_back(static_cast<unsigned>(&profile(k, i, j) - profile.data().data()));
                            value.push_back(x);
                        }
                    }
            cells_ = static_cast<unsigned>(index.size());
            if (cells_ > 0) {
                index_.assign(index);
                value_.assign(value);
            }
            std::vector<double> factor(weights.size());
            for (std::size_t s = 0; s < weights.size(); ++s) factor[s] = dt * source_rate * weights[s];
            factor_.assign(factor);
        }

        SourceView view() const { return {index_.data(), value_.data(), factor_.data(), cells_}; }
        int species() const noexcept { return species_; }
        // Number of nonzero profile cells (per species).
        unsigned cells() const noexcept { return cells_; }

        // Adds the source to every species and rigidity bin of state.
        void apply(StateView state, cudaStream_t stream = nullptr) const;

    private:
        int nrigidity_, nR_, nz_, species_;
        unsigned cells_ = 0;
        DeviceBuffer<unsigned> index_;
        DeviceBuffer<double> value_;
        DeviceBuffer<double> factor_;
    };

    // One thread per listed cell and species (cell fastest). Cells with a zero profile
    // (+0.0 or -0.0) and all ghost cells are left untouched.
    void launch_source(StateView state, SourceView source, cudaStream_t stream = nullptr);

} // namespace cr_cuda
