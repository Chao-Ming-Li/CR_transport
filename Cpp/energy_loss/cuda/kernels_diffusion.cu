// CN-ADI diffusion kernels (CUDA_PORT.md step 4, CUDA_PORT_CODEX.md C4). See kernels_diffusion.cuh.
#include "kernels_diffusion.cuh"
#include "kernels_boundary.cuh"

#include <algorithm>
#include <stdexcept>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        // c + half_dt * (lower * (below - c) + upper * (above - c)), each operation rounded,
        // evaluated in the order of the CPU expression in Solver::advance_plane.
        __device__ __forceinline__ double explicit_half_step(double c, double below, double above,
                                                             double lower, double upper, double half_dt) {
            const double down = __dmul_rn(lower, __dsub_rn(below, c));
            const double up = __dmul_rn(upper, __dsub_rn(above, c));
            return __dadd_rn(c, __dmul_rn(half_dt, __dadd_rn(down, up)));
        }

        // In-place Thomas solve of a line x[0], x[stride], ..., as Solver::Axis::solve.
        __device__ __forceinline__ void thomas(double *x, std::size_t stride, int n,
                                               const double *a, const double *cp, const double *inverse_pivot) {
            double previous = __dmul_rn(x[0], inverse_pivot[0]);
            x[0] = previous;
            for (int m = 1; m < n; ++m) {
                double &value = x[m * stride];
                previous = __dmul_rn(__dsub_rn(value, __dmul_rn(a[m], previous)), inverse_pivot[m]);
                value = previous;
            }
            double next = previous;
            for (int m = n - 2; m >= 0; --m) {
                double &value = x[m * stride];
                next = __dsub_rn(value, __dmul_rn(cp[m], next));
                value = next;
            }
        }

        // Step 1: (I - dt/2 L_R) intermediate = (I + dt/2 L_z) initial. Thread = line (s, k, j).
        __global__ void radial_sweep(StateView v, double *scratch, DiffusionView t, std::size_t lines) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= lines) return;
            const std::size_t sk = n / v.nz;
            const int j = static_cast<int>(n - sk * v.nz);
            const int s = static_cast<int>(sk / v.nrigidity);
            const int k = static_cast<int>(sk - static_cast<std::size_t>(s) * v.nrigidity);
            const int kk = t.uniform ? 0 : k;
            const std::size_t base = s * v.species_stride + k * v.plane;
            const double *in = v.q + base + NG * v.row + NG;  // in[i*row + j] = n(i, j)
            double *out = scratch + base + NG * v.row + NG;

            const double lower = t.vertical_lower[kk * t.nz + j], upper = t.vertical_upper[kk * t.nz + j];
            const int jb = j > 0 ? j - 1 : 0; // reflecting lower ghost: n(i, -1) = n(i, 0)
            const bool has_above = j + 1 < v.nz; // absorbing outer ghost: n(i, nz) = 0
            const std::size_t r = static_cast<std::size_t>(kk) * t.nR;
            const double *a = t.radial_a + r, *cp = t.radial_cp + r, *inverse_pivot = t.radial_inverse_pivot + r;
            // C11: the explicit z half step of row i feeds the Thomas forward elimination
            // directly (same values and order as materializing it first, one pass less).
            double *x = out + j;
            double previous = 0.0;
            for (int i = 0; i < v.nR; ++i) {
                const double *cell = in + static_cast<std::size_t>(i) * v.row;
                const double c = cell[j];
                const double above = has_above ? cell[j + 1] : 0.0;
                const double value = explicit_half_step(c, cell[jb], above, lower, upper, t.half_dt);
                previous = i == 0 ? __dmul_rn(value, inverse_pivot[0])
                                  : __dmul_rn(__dsub_rn(value, __dmul_rn(a[i], previous)), inverse_pivot[i]);
                x[static_cast<std::size_t>(i) * v.row] = previous;
            }
            double next = previous;
            for (int i = v.nR - 2; i >= 0; --i) {
                double &value = x[static_cast<std::size_t>(i) * v.row];
                next = __dsub_rn(value, __dmul_rn(cp[i], next));
                value = next;
            }
        }

        // Step 2: (I - dt/2 L_z) result = (I + dt/2 L_R) intermediate. Thread = line (s, k, i).
        // Also writes the z ghosts of row i: n(i,-1) = n(i,0), n(i,-2) = n(i,1), n(i,nz) = n(i,nz+1) = 0.
        __global__ void vertical_sweep(StateView v, const double *scratch, DiffusionView t, std::size_t lines) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= lines) return;
            const std::size_t sk = n / v.nR;
            const int i = static_cast<int>(n - sk * v.nR);
            const int s = static_cast<int>(sk / v.nrigidity);
            const int k = static_cast<int>(sk - static_cast<std::size_t>(s) * v.nrigidity);
            const int kk = t.uniform ? 0 : k;
            const std::size_t base = s * v.species_stride + k * v.plane;
            const double *mid = scratch + base + NG * v.row + NG;
            double *row = v.q + base + static_cast<std::size_t>(i + NG) * v.row + NG; // row[j] = n(i, j)

            const double lower = t.radial_lower[kk * t.nR + i], upper = t.radial_upper[kk * t.nR + i];
            const double *center = mid + static_cast<std::size_t>(i) * v.row;
            const double *below = mid + static_cast<std::size_t>(i > 0 ? i - 1 : 0) * v.row; // reflecting inner ghost
            const double *above = i + 1 < v.nR ? mid + static_cast<std::size_t>(i + 1) * v.row : nullptr; // absorbing outer ghost
            for (int j = 0; j < v.nz; ++j) {
                const double c = center[j];
                row[j] = explicit_half_step(c, below[j], above ? above[j] : 0.0, lower, upper, t.half_dt);
            }
            const std::size_t z = static_cast<std::size_t>(kk) * t.nz;
            thomas(row, 1, v.nz, t.vertical_a + z, t.vertical_cp + z, t.vertical_inverse_pivot + z);

            // Same order as the first loop of apply_boundary_conditions.
            row[v.nz] = 0.0;
            row[v.nz + 1] = 0.0;
            row[-1] = row[0];
            row[-2] = row[1];
        }

        // Step 9: the vertical sweep tiled through shared memory. A block owns L
        // consecutive lines (s, k, i), each a full row of nz + 2*NG values in shared
        // memory (pitch odd in doubles, so the per-line Thomas accesses of a warp do not
        // conflict). Phase 1, all threads, j fastest (coalesced): the explicit R half
        // step from scratch into the tile. Phase 2, one thread per line: Thomas in
        // shared memory, then the z ghosts. Phase 3, all threads: the rows, ghosts
        // included, back to the state (coalesced). Same arithmetic, in the same order,
        // as vertical_sweep, so the result is bitwise identical.
        __global__ void vertical_sweep_tiled(StateView v, const double *scratch, DiffusionView t, std::size_t lines, int pitch, int L) {
            extern __shared__ double tile[];
            const std::size_t first = static_cast<std::size_t>(blockIdx.x) * L;
            const int nz = v.nz, width = nz + 2 * NG;

            for (int idx = threadIdx.x; idx < L * nz; idx += blockDim.x) {
                const int l = idx / nz, j = idx - l * nz;
                const std::size_t n = first + l;
                if (n >= lines) break; // idx only grows, so every later idx is out of range too
                const std::size_t sk = n / v.nR;
                const int i = static_cast<int>(n - sk * v.nR);
                const int kk = t.uniform ? 0 : static_cast<int>(sk % v.nrigidity);
                const double *mid = scratch + sk * v.plane + NG * v.row + NG; // mid[i*row + j] = intermediate(i, j)
                const double lower = t.radial_lower[kk * t.nR + i], upper = t.radial_upper[kk * t.nR + i];
                const double c = mid[static_cast<std::size_t>(i) * v.row + j];
                const double below = mid[static_cast<std::size_t>(i > 0 ? i - 1 : 0) * v.row + j];
                const double above = i + 1 < v.nR ? mid[static_cast<std::size_t>(i + 1) * v.row + j] : 0.0;
                tile[l * pitch + NG + j] = explicit_half_step(c, below, above, lower, upper, t.half_dt);
            }
            __syncthreads();

            if (threadIdx.x < L && first + threadIdx.x < lines) {
                const std::size_t n = first + threadIdx.x;
                const int kk = t.uniform ? 0 : static_cast<int>((n / v.nR) % v.nrigidity);
                double *row = tile + threadIdx.x * pitch + NG;
                const std::size_t z = static_cast<std::size_t>(kk) * t.nz;
                thomas(row, 1, nz, t.vertical_a + z, t.vertical_cp + z, t.vertical_inverse_pivot + z);
                row[nz] = 0.0;
                row[nz + 1] = 0.0;
                row[-1] = row[0];
                row[-2] = row[1];
            }
            __syncthreads();

            for (int idx = threadIdx.x; idx < L * width; idx += blockDim.x) {
                const int l = idx / width, m = idx - l * width;
                const std::size_t n = first + l;
                if (n >= lines) break;
                const std::size_t sk = n / v.nR;
                const int i = static_cast<int>(n - sk * v.nR);
                v.q[sk * v.plane + static_cast<std::size_t>(i + NG) * v.row + m] = tile[l * pitch + m];
            }
        }

        constexpr std::size_t TILE_SHARED_LIMIT = 48 * 1024; // no opt-in needed below this

        int tile_pitch(int nz) { return (nz + 2 * DeviceState::NG) | 1; } // odd: no bank conflicts in phase 2
        std::size_t tile_bytes(int lines, int nz) { return static_cast<std::size_t>(lines) * tile_pitch(nz) * sizeof(double); }

        unsigned blocks_for(std::size_t n) { return static_cast<unsigned>((n + THREADS - 1) / THREADS); }

    } // namespace

    void launch_diffusion_radial(StateView state, double *scratch, DiffusionView t, cudaStream_t stream) {
        const std::size_t lines = static_cast<std::size_t>(state.species) * state.nrigidity * state.nz;
        if (lines == 0) return;
        radial_sweep<<<blocks_for(lines), THREADS, 0, stream>>>(state, scratch, t, lines);
        CUDA_CHECK_KERNEL();
    }

    void launch_diffusion_vertical_tiled(StateView state, const double *scratch, DiffusionView t, int L, int threads,
                                         cudaStream_t stream) {
        const std::size_t lines = static_cast<std::size_t>(state.species) * state.nrigidity * state.nR;
        if (lines == 0) return;
        if (L < 1 || threads < L || threads > 1024) throw std::invalid_argument("Diffusion tile needs 1 <= lines <= threads <= 1024");
        const int pitch = tile_pitch(state.nz);
        const std::size_t shared = tile_bytes(L, state.nz);
        if (shared > TILE_SHARED_LIMIT) {
            int device = 0, optin = 0;
            CUDA_CHECK(cudaGetDevice(&device));
            CUDA_CHECK(cudaDeviceGetAttribute(&optin, cudaDevAttrMaxSharedMemoryPerBlockOptin, device));
            if (shared > static_cast<std::size_t>(optin))
                throw std::invalid_argument("Diffusion z tile exceeds the device's shared memory per block");
            CUDA_CHECK(cudaFuncSetAttribute(vertical_sweep_tiled, cudaFuncAttributeMaxDynamicSharedMemorySize, static_cast<int>(shared)));
        }
        const unsigned blocks = static_cast<unsigned>((lines + L - 1) / L);
        vertical_sweep_tiled<<<blocks, threads, shared, stream>>>(state, scratch, t, lines, pitch, L);
        CUDA_CHECK_KERNEL();
    }

    namespace {
        // Shared memory and thread limits of the current device's SMs (queried once per device).
        struct SmLimits {
            int shared_per_sm, reserved_per_block, threads_per_sm;
        };
        SmLimits sm_limits() {
            static int cached_device = -1;
            static SmLimits cached{};
            int device = 0;
            CUDA_CHECK(cudaGetDevice(&device));
            if (device != cached_device) {
                CUDA_CHECK(cudaDeviceGetAttribute(&cached.shared_per_sm, cudaDevAttrMaxSharedMemoryPerMultiprocessor, device));
                CUDA_CHECK(cudaDeviceGetAttribute(&cached.reserved_per_block, cudaDevAttrReservedSharedMemoryPerBlock, device));
                CUDA_CHECK(cudaDeviceGetAttribute(&cached.threads_per_sm, cudaDevAttrMaxThreadsPerMultiProcessor, device));
                cached_device = device;
            }
            return cached;
        }
        constexpr int TILE_BLOCKS_PER_SM = 3;
    } // namespace

    int diffusion_tile_lines(int nz) {
        // C11: Thomas (phase 2) is one serial chain per line, so the sweep is limited by the
        // lines resident per SM. The largest tile of which three blocks fit in an SM's shared
        // memory (codex grid on sm_86: 20 lines, 3 x 33 KB of 100 KB); three blocks let the
        // coalesced phases of one block overlap the Thomas phase of another.
        const SmLimits m = sm_limits();
        const long long per_block = m.shared_per_sm / TILE_BLOCKS_PER_SM - m.reserved_per_block;
        const long long lines = per_block / static_cast<long long>(tile_bytes(1, nz));
        return lines >= 1 ? static_cast<int>(lines < 1024 ? lines : 1024) : -1;
    }

    int diffusion_tile_threads() {
        const int threads = sm_limits().threads_per_sm / TILE_BLOCKS_PER_SM / 32 * 32; // 512 on sm_86, 672 on sm_80
        return threads < 1024 ? threads : 1024;
    }

    void launch_diffusion_vertical(StateView state, const double *scratch, DiffusionView t, cudaStream_t stream, int tile_lines) {
        const std::size_t lines = static_cast<std::size_t>(state.species) * state.nrigidity * state.nR;
        if (lines == 0) return;
        const int L = tile_lines == 0 ? diffusion_tile_lines(state.nz) : tile_lines;
        if (L == -1) {
            // Rows too long for any tile: the untiled sweep, one thread per line in global memory.
            vertical_sweep<<<blocks_for(lines), THREADS, 0, stream>>>(state, scratch, t, lines);
            CUDA_CHECK_KERNEL();
            return;
        }
        if (L < 1 || L > 1024) throw std::invalid_argument("Diffusion tile lines must be 0, -1 or 1..1024");
        const int rounded = (L + 31) / 32 * 32;
        const int threads = diffusion_tile_threads();
        launch_diffusion_vertical_tiled(state, scratch, t, L, rounded > threads ? rounded : threads, stream);
    }

    DeviceDiffusion::DeviceDiffusion(const cr_diffusion::Solver::Tables &t) : tables_(t), view_(tables_.view()) {}

    void DeviceDiffusion::set_tile_lines(int lines) {
        if (lines < -1 || lines > 1024) throw std::invalid_argument("Diffusion tile lines must be 0, -1 or 1..1024");
        tile_lines_ = lines;
    }

    void DeviceDiffusion::prepare(StateView state) {
        if (view_.active)
            scratch_.allocate(std::max(scratch_.size(), static_cast<std::size_t>(state.species) * state.species_stride));
    }

    void DeviceDiffusion::apply(StateView state, cudaStream_t stream) {
        if (state.nR != view_.nR || state.nz != view_.nz || (!view_.uniform && state.nrigidity != view_.nrigidity))
            throw std::invalid_argument("Diffusion density must match construction grids");
        if (!view_.active) return;
        prepare(state);
        launch_diffusion_radial(state, scratch_.data(), view_, stream);
        launch_diffusion_vertical(state, scratch_.data(), view_, stream, tile_lines_);
        launch_radial_ghosts(state, stream);
    }

} // namespace cr_cuda
