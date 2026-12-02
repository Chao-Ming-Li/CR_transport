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

    // Kernel-side view. profile has the single-species Field3D layout (ghosts
    // included, same plane/row strides as StateView); factor has one entry per species.
    struct SourceView {
        const double *profile;
        const double *factor;
    };

    class DeviceSource {
    public:
        // factor[s] = dt * source_rate * weights[s], as on the host.
        DeviceSource(const Field3D &profile, const std::vector<double> &weights, double dt, double source_rate)
            : nrigidity_(profile.nrigidity()), nR_(profile.nR()), nz_(profile.nz()),
              species_(static_cast<int>(weights.size())), profile_(profile.data().size()) {
            if (weights.empty()) throw std::invalid_argument("DeviceSource needs at least one species weight");
            profile_.upload(profile.data().data(), profile.data().size());
            std::vector<double> factor(weights.size());
            for (std::size_t s = 0; s < weights.size(); ++s) factor[s] = dt * source_rate * weights[s];
            factor_.assign(factor);
        }

        SourceView view() const { return {profile_.data(), factor_.data()}; }
        int species() const noexcept { return species_; }

        // Adds the source to every species and rigidity bin of state.
        void apply(StateView state, cudaStream_t stream = nullptr) const;

    private:
        int nrigidity_, nR_, nz_, species_;
        DeviceBuffer<double> profile_;
        DeviceBuffer<double> factor_;
    };

    // One thread per physical cell (s, k, i, j), j fastest. Cells with a zero
    // profile (+0.0 or -0.0) and all ghost cells are left untouched.
    void launch_source(StateView state, SourceView source, cudaStream_t stream = nullptr);

} // namespace cr_cuda
