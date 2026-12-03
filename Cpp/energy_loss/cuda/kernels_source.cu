// Source injection kernel (CUDA_PORT.md step 3; sparse list, CUDA_PORT_CODEX.md C11). See kernels_source.cuh.
#include "kernels_source.cuh"

namespace cr_cuda {

    namespace {

        __global__ void source_kernel(StateView v, SourceView src, std::size_t total) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= total) return;
            const std::size_t s = n / src.cells, c = n - s * src.cells;
            double &q = v.q[s * v.species_stride + src.index[c]];
            q = __dadd_rn(q, __dmul_rn(src.factor[s], src.value[c]));
        }

    } // namespace

    void launch_source(StateView state, SourceView source, cudaStream_t stream) {
        const std::size_t total = static_cast<std::size_t>(state.species) * source.cells;
        if (total == 0) return;
        const int threads = 256;
        const auto blocks = static_cast<unsigned>((total + threads - 1) / threads);
        source_kernel<<<blocks, threads, 0, stream>>>(state, source, total);
        CUDA_CHECK_KERNEL();
    }

    void DeviceSource::apply(StateView state, cudaStream_t stream) const {
        if (state.species != species_ || state.nrigidity != nrigidity_ || state.nR != nR_ || state.nz != nz_)
            throw std::invalid_argument("DeviceSource shape differs from the device state");
        launch_source(state, view(), stream);
    }

} // namespace cr_cuda
