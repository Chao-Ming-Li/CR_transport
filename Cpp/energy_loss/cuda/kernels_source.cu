// Source injection kernel (CUDA_PORT.md step 3). See kernels_source.cuh.
#include "kernels_source.cuh"

namespace cr_cuda {

    namespace {

        __global__ void source_kernel(StateView v, SourceView src, std::size_t cells_per_plane, std::size_t total) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= total) return;
            // n = ((s * nrigidity + k) * nR + i) * nz + j
            const std::size_t sk = n / cells_per_plane;
            const int ij = static_cast<int>(n - sk * cells_per_plane);
            const int i = ij / v.nz, j = ij - i * v.nz;
            const int s = static_cast<int>(sk / v.nrigidity);
            const int k = static_cast<int>(sk - static_cast<std::size_t>(s) * v.nrigidity);
            const std::size_t cell = k * v.plane + static_cast<std::size_t>(i + DeviceState::NG) * v.row + (j + DeviceState::NG);
            const double profile = src.profile[cell];
            if (profile == 0.0) return; // codex main.cpp injects only nonzero profile cells.
            double &q = v.q[s * v.species_stride + cell];
            q = __dadd_rn(q, __dmul_rn(src.factor[s], profile));
        }

    } // namespace

    void launch_source(StateView state, SourceView source, cudaStream_t stream) {
        const std::size_t cells_per_plane = static_cast<std::size_t>(state.nR) * state.nz;
        const std::size_t total = static_cast<std::size_t>(state.species) * state.nrigidity * cells_per_plane;
        if (total == 0) return;
        const int threads = 256;
        const auto blocks = static_cast<unsigned>((total + threads - 1) / threads);
        source_kernel<<<blocks, threads, 0, stream>>>(state, source, cells_per_plane, total);
        CUDA_CHECK_KERNEL();
    }

    void DeviceSource::apply(StateView state, cudaStream_t stream) const {
        if (state.species != species_ || state.nrigidity != nrigidity_ || state.nR != nR_ || state.nz != nz_)
            throw std::invalid_argument("DeviceSource shape differs from the device state");
        launch_source(state, view(), stream);
    }

} // namespace cr_cuda
