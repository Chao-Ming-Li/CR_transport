// Nuclear reaction kernel (CUDA_PORT.md steps 7 and 9, CUDA_PORT_CODEX.md C7). See kernels_nuclear.cuh.
#include "kernels_nuclear.cuh"

#include <stdexcept>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int MAX_THREADS = 1024;
        constexpr int MAX_LANES = 64;                        // rigidity lanes per block (threadIdx.y)
        constexpr std::size_t SHARED_LIMIT = 48 * 1024;      // no opt-in needed below this

        // Values of one cell: q(s, k) for this thread's cell. Global: the state itself;
        // Shared: the block's copy, laid out [s][k][cell] (cell fastest, conflict-free).
        struct GlobalCell {
            double *q;                  // q(0, 0) of the cell
            std::size_t species_stride, plane;
            __device__ double &operator()(int s, int k) const {
                return q[static_cast<std::size_t>(s) * species_stride + static_cast<std::size_t>(k) * plane];
            }
        };
        struct SharedCell {
            double *q;                  // tile + c
            int nRg, cells;             // cells = blockDim.x
            __device__ double &operator()(int s, int k) const { return q[(s * nRg + k) * cells]; }
        };

        // Updates every bin of every species of one cell, species in `order`; lane y of
        // the block handles bins y, y + blockDim.y, ... Daughter bins of one species
        // read only other species (a species is never its own parent; DeviceNuclear
        // checks it), so the bins of a species are independent. The block synchronizes
        // after each species, so a daughter reads its parents of the same cell already
        // updated, as the CPU does. The arithmetic per bin is that of codex
        // cr_nuclear::Solver::advance, in the same order:
        //   source += (decay ? 1.0 : gas) * rate * parent;
        //   q = (q + dt * source) / (1.0 + dt * (gas * destruction + decay_rate)).
        template <class Cell>
        __device__ void react(const Cell &q, const NuclearView &t, double gas, bool active) {
            const double dt = t.dt;
            for (int n = 0; n < t.count; ++n) {
                const int s = t.order[n];
                for (int k = threadIdx.y; active && k < t.nRg; k += blockDim.y) {
                    const int b = s * t.nRg + k;
                    double source = 0.0;
                    for (int e = t.offsets[b]; e < t.offsets[b + 1]; ++e) {
                        const double factor = t.decay[e] ? 1.0 : gas;
                        source = __dadd_rn(source, __dmul_rn(__dmul_rn(factor, t.rate[e]), q(t.parent[e], t.parent_bin[e])));
                    }
                    const double rate = __dadd_rn(__dmul_rn(gas, t.destruction[b]), t.decay_rate[b]);
                    double &x = q(s, k);
                    x = __ddiv_rn(__dadd_rn(x, __dmul_rn(dt, source)), __dadd_rn(1.0, __dmul_rn(dt, rate)));
                }
                __syncthreads(); // inactive threads too: every thread reaches every barrier
            }
        }

        __device__ __forceinline__ std::size_t cell_offset(const StateView &v, int r) {
            const int i = r / v.nz, j = r - i * v.nz;
            return static_cast<std::size_t>(i + NG) * v.row + (j + NG);
        }

        // Block = blockDim.x adjacent cells x blockDim.y lanes, state read in place.
        __global__ void nuclear_global(StateView v, NuclearView t, int cells) {
            const int r = blockIdx.x * blockDim.x + threadIdx.x; // i*nz + j
            const bool active = r < cells;
            const GlobalCell q{v.q + (active ? cell_offset(v, r) : 0), v.species_stride, v.plane};
            react(q, t, active ? t.gas[r] : 0.0, active);
        }

        // Step 9: the block's cells (all species and bins) are copied to shared memory,
        // updated there, and written back once: each parent value is read ~ten times
        // per daughter species, which otherwise goes to global memory.
        __global__ void nuclear_shared(StateView v, NuclearView t, int cells) {
            extern __shared__ double tile[];
            const int C = blockDim.x, first = blockIdx.x * C;
            const int threads = C * blockDim.y, tid = threadIdx.y * C + threadIdx.x;
            const int values = t.count * t.nRg * C;
            for (int idx = tid; idx < values; idx += threads) {
                const int c = idx % C, sk = idx / C;
                if (first + c < cells) tile[idx] = v.q[static_cast<std::size_t>(sk) * v.plane + cell_offset(v, first + c)];
            }
            __syncthreads();
            const int r = first + threadIdx.x;
            const bool active = r < cells;
            react(SharedCell{tile + threadIdx.x, t.nRg, C}, t, active ? t.gas[r] : 0.0, active);
            for (int idx = tid; idx < values; idx += threads) {
                const int c = idx % C, sk = idx / C;
                if (first + c < cells) v.q[static_cast<std::size_t>(sk) * v.plane + cell_offset(v, first + c)] = tile[idx];
            }
        }

    } // namespace

    void launch_nuclear(StateView state, NuclearView t, cudaStream_t stream) {
        const int cells = state.nR * state.nz;
        if (t.dt == 0.0 || cells == 0 || t.count == 0 || t.nRg == 0) return;
        const int lanes = t.nRg < MAX_LANES ? t.nRg : MAX_LANES;
        // Most adjacent cells (16, 8, ..., 1) whose values fit in shared memory.
        const std::size_t per_cell = static_cast<std::size_t>(t.count) * t.nRg * sizeof(double);
        int C = 16;
        while (C > 1 && (C * per_cell > SHARED_LIMIT || C * lanes > MAX_THREADS)) C /= 2;
        if (C * per_cell <= SHARED_LIMIT) {
            nuclear_shared<<<(cells + C - 1) / C, dim3(C, lanes), C * per_cell, stream>>>(state, t, cells);
        } else {
            // Too many species x bins for one cell in shared memory: read the state in place.
            nuclear_global<<<(cells + 15) / 16, dim3(16, lanes), 0, stream>>>(state, t, cells);
        }
        CUDA_CHECK_KERNEL();
    }

    void DeviceNuclear::apply(StateView state, cudaStream_t stream) const {
        if (state.species != view_.count || state.nR != view_.nR || state.nz != view_.nz || state.nrigidity != view_.nRg)
            throw std::invalid_argument("Nuclear density must match the selected isotopes and grids");
        launch_nuclear(state, view_, stream);
    }

} // namespace cr_cuda
