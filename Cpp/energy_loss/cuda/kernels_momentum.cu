// Momentum CN kernel (CUDA_PORT.md step 6). See kernels_momentum.cuh.
#include "kernels_momentum.cuh"

#include <stdexcept>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        __global__ void momentum_kernel(StateView v, MomentumView t, std::size_t total) {
            const std::size_t m = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (m >= total) return;
            const std::size_t cells = static_cast<std::size_t>(v.nR) * v.nz;
            const std::size_t s = m / cells;
            const int r = static_cast<int>(m - s * cells); // i*nz + j
            const int i = r / v.nz, j = r - i * v.nz;
            const int n = t.n;
            const std::size_t stride = v.plane; // q[k*stride] = q(k, i, j)
            double *q = v.q + s * v.species_stride + static_cast<std::size_t>(i + NG) * v.row + (j + NG);

            const std::size_t sys = static_cast<std::size_t>(t.cell_system[r]) * n;
            const double *lower = t.lower + sys, *diagonal = t.diagonal + sys, *upper = t.upper + sys;
            const double *sub = t.sub + sys, *inverse_pivot = t.inverse_pivot + sys, *cp = t.cp + sys;

            // Upward sweep: explicit rhs from old q, then forward elimination into q.
            double old_previous = 0.0, old_current = q[0], y_previous = 0.0;
            for (int k = 0; k < n; ++k) {
                const double old_next = k + 1 < n ? q[(k + 1) * stride] : 0.0;
                double rhs = __dmul_rn(diagonal[k], old_current);
                if (k > 0) rhs = __dadd_rn(rhs, __dmul_rn(lower[k], old_previous));
                if (k + 1 < n) rhs = __dadd_rn(rhs, __dmul_rn(upper[k], old_next));
                const double y = k == 0 ? __dmul_rn(rhs, inverse_pivot[0])
                                        : __dmul_rn(__dsub_rn(rhs, __dmul_rn(sub[k], y_previous)), inverse_pivot[k]);
                q[k * stride] = y;
                y_previous = y;
                old_previous = old_current;
                old_current = old_next;
            }
            // Downward sweep: back substitution in place (q_(n-1) = y_(n-1) already).
            double x_next = y_previous;
            for (int k = n - 2; k >= 0; --k) {
                double &x = q[k * stride];
                x_next = __dsub_rn(x, __dmul_rn(cp[k], x_next));
                x = x_next;
            }
        }

    } // namespace

    void launch_momentum(StateView state, MomentumView t, cudaStream_t stream) {
        const std::size_t total = static_cast<std::size_t>(state.species) * state.nR * state.nz;
        if (total == 0 || t.n == 0) return;
        momentum_kernel<<<static_cast<unsigned>((total + THREADS - 1) / THREADS), THREADS, 0, stream>>>(state, t, total);
        CUDA_CHECK_KERNEL();
    }

    void DeviceMomentum::apply(StateView state, cudaStream_t stream) const {
        if (state.nR != view_.nR || state.nz != view_.nz || state.nrigidity != view_.n)
            throw std::invalid_argument("Momentum density must match the construction grids");
        launch_momentum(state, view_, stream);
    }

} // namespace cr_cuda
