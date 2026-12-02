// pp loss kernels (CUDA_PORT_CODEX.md step C8). See kernels_pp.cuh.
#include "kernels_pp.cuh"

#include <cmath>
#include <stdexcept>
#include <vector>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        // face_factor of pp_solver.cpp; bin_factor = expm1(log_width)/log_width from the host.
        __device__ double face_factor(double below, double center, double above, double log_width, double bin_factor,
                                      bool has_below, bool has_above) {
            if (center <= 0.0 || (has_below && below <= 0.0) || (has_above && above <= 0.0)) return 1.0;
            const double log_center = log(center);
            double left = has_below ? __dsub_rn(log(below), log_center) : 0.0;
            double right = has_above ? __dsub_rn(log_center, log(above)) : 0.0;
            if (!has_below) left = right;
            if (!has_above) right = left;
            if (__dmul_rn(left, right) <= 0.0) return 1.0;
            double slope_width = fabs(left) < fabs(right) ? left : right;
            slope_width = slope_width < -10.0 ? -10.0 : 10.0 < slope_width ? 10.0 : slope_width; // std::clamp
            const double exponent = __dsub_rn(slope_width, log_width);
            const double normalization = fabs(exponent) < 1e-8
                ? __dadd_rn(1.0, __dmul_rn(0.5, exponent))
                : __ddiv_rn(exponent, -expm1(-exponent));
            return __dmul_rn(bin_factor, normalization);
        }

        __global__ void pp_discrete(StateView v, int species, PpView t, unsigned cells) {
            const unsigned r = blockIdx.x * blockDim.x + threadIdx.x; // i*nz + j
            if (r >= cells) return;
            const int i = static_cast<int>(r / v.nz), j = static_cast<int>(r - i * v.nz);
            double *q = v.q + species * v.species_stride + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            const std::size_t plane = v.plane;
            const double gas = t.gas[r];
            for (int k = t.n - 1; k >= 0; --k) {
                double value = q[k * plane];
                for (int e = t.offsets[k]; e < t.offsets[k + 1]; ++e)
                    value = __dadd_rn(value, __dmul_rn(__dmul_rn(gas, t.coefficient[e]), q[t.parent[e] * plane]));
                q[k * plane] = __ddiv_rn(value, __dadd_rn(1.0, __dmul_rn(gas, t.removal[k])));
            }
        }

        __global__ void pp_continuous(StateView v, int species, PpView t, const double *bin_factor, unsigned cells) {
            const unsigned r = blockIdx.x * blockDim.x + threadIdx.x;
            if (r >= cells) return;
            const double gas = t.gas[r];
            if (gas == 0.0) return;
            const int i = static_cast<int>(r / v.nz), j = static_cast<int>(r - i * v.nz);
            double *q = v.q + species * v.species_stride + static_cast<std::size_t>(i + NG) * v.row + (j + NG);
            const std::size_t plane = v.plane;
            const int top = t.n - 1;
            double above_old = 0.0, above_factor = 1.0, above_new = 0.0;
            for (int k = top; k >= 0; --k) {
                const double old = q[k * plane];
                const double below = k > 0 ? q[(k - 1) * plane] : 0.0;
                const double factor = face_factor(below, old, above_old, t.log_width[k], bin_factor[k], k > 0, k < top);
                double value = old;
                if (t.offsets[k] < t.offsets[k + 1])
                    value = __dadd_rn(value, __dmul_rn(__dmul_rn(__dmul_rn(gas, t.coefficient[t.offsets[k]]), above_factor), above_new));
                value = __ddiv_rn(value, __dadd_rn(1.0, __dmul_rn(__dmul_rn(gas, t.removal[k]), factor)));
                q[k * plane] = value;
                above_old = old;
                above_factor = factor;
                above_new = value;
            }
        }

    } // namespace

    DevicePp::DevicePp(const cr_pp::Solver::Tables &t) : tables_(t), view_(tables_.view()) {
        if (t.continuous) {
            for (int k = 0; k < t.n; ++k) {
                const int incoming = t.offsets[k + 1] - t.offsets[k];
                if (incoming > 1 || (incoming == 1 && t.parent[t.offsets[k]] != k + 1))
                    throw std::invalid_argument("Continuous pp expects at most one incoming bin, k + 1");
            }
            std::vector<double> factor(t.n);
            for (int k = 0; k < t.n; ++k) factor[k] = std::expm1(t.log_width[k]) / t.log_width[k]; // Host libm, as the CPU.
            bin_factor_.assign(factor);
        }
    }

    void DevicePp::apply(StateView state, int species, cudaStream_t stream) const {
        if (species < 0 || species >= state.species || state.nR != view_.nR || state.nz != view_.nz || state.nrigidity != view_.n)
            throw std::invalid_argument("pp density must match the construction grids");
        const std::size_t cells = static_cast<std::size_t>(state.nR) * state.nz;
        if (cells == 0 || view_.n == 0) return;
        if (cells >= (std::size_t{1} << 31)) throw std::invalid_argument("pp grid too large for 32-bit kernel indices");
        const unsigned blocks = static_cast<unsigned>((cells + THREADS - 1) / THREADS);
        if (view_.continuous)
            pp_continuous<<<blocks, THREADS, 0, stream>>>(state, species, view_, bin_factor_.data(), static_cast<unsigned>(cells));
        else
            pp_discrete<<<blocks, THREADS, 0, stream>>>(state, species, view_, static_cast<unsigned>(cells));
        CUDA_CHECK_KERNEL();
    }

} // namespace cr_cuda
