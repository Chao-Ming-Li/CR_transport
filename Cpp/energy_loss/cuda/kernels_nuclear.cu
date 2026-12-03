// Nuclear reaction kernel (CUDA_PORT.md steps 7 and 9, CUDA_PORT_CODEX.md C7, C11 and C14). See kernels_nuclear.cuh.
#include "kernels_nuclear.cuh"
#include "fast_divide.cuh"

#include <cstdint>
#include <cstring>
#include <map>
#include <stdexcept>
#include <vector>

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int MAX_THREADS = 1024;
        constexpr int MAX_LANES = 64;                        // rigidity lanes per block (threadIdx.y)
        constexpr std::size_t SHARED_LIMIT = 48 * 1024;      // no opt-in needed below this

        // d_b = 1 + dt * (gas * destruction_b + decay_rate_b), as the CPU, and its
        // reciprocal for divide() (fast_divide.cuh). unit = cell or class.
        __global__ void denominators(NuclearView t, const double *unit_gas, int units, bool per_class,
                                     double *denominator, double *reciprocal) {
            const int bins = t.count * t.nRg;
            const long long n = blockIdx.x * static_cast<long long>(blockDim.x) + threadIdx.x;
            if (n >= static_cast<long long>(bins) * units) return;
            const int b = static_cast<int>(n / units), u = static_cast<int>(n - static_cast<long long>(b) * units);
            const double gas = unit_gas[u];
            const double rate = __dadd_rn(__dmul_rn(gas, t.destruction[b]), t.decay_rate[b]);
            const double d = __dadd_rn(1.0, __dmul_rn(t.dt, rate));
            const std::size_t index = per_class ? static_cast<std::size_t>(u) * bins + b : static_cast<std::size_t>(b) * units + u;
            denominator[index] = d;
            reciprocal[index] = reciprocal_or_zero(d);
        }

        // (decay_e ? 1 : gas_c) * rate_e per class c (1.0 * rate is rate exactly).
        __global__ void class_products(NuclearView t, const double *class_gas, int classes, int entries, double *product) {
            const long long n = blockIdx.x * static_cast<long long>(blockDim.x) + threadIdx.x;
            if (n >= static_cast<long long>(classes) * entries) return;
            const int c = static_cast<int>(n / entries), e = static_cast<int>(n - static_cast<long long>(c) * entries);
            product[n] = __dmul_rn(t.decay[e] ? 1.0 : class_gas[c], t.rate[e]);
        }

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

        // Updates every bin of every species of cell r, species in `order`; lane y of
        // the block handles bins y, y + blockDim.y, ... Daughter bins of one species
        // read only other species (a species is never its own parent; DeviceNuclear
        // checks it), so the bins of a species are independent. The block synchronizes
        // after each species, so a daughter reads its parents of the same cell already
        // updated, as the CPU does. The arithmetic per bin is that of codex
        // cr_nuclear::Solver::advance, in the same order:
        //   source += (decay ? 1.0 : gas) * rate * parent;
        //   q = (q + dt * source) / (1.0 + dt * (gas * destruction + decay_rate)).
        // Classes: (decay ? 1.0 : gas) * rate and the denominator come from the class tables.
        // Record: the source of every bin is also stored in record(s, k).
        template <bool Classes, bool Record, class Cell>
        __device__ void react(const Cell &q, const NuclearView &t, const NuclearPrecomputed &p, int r, int cells, bool active,
                              const GlobalCell &record) {
            const double dt = t.dt;
            const int bins = t.count * t.nRg;
            const double gas = !Classes && active ? t.gas[r] : 0.0;
            const int c = Classes && active ? p.gas_class[r] : 0;
            const double *product = p.product + static_cast<std::size_t>(c) * p.entries;
            for (int n = 0; n < t.count; ++n) {
                const int s = t.order[n];
                for (int k = threadIdx.y; active && k < t.nRg; k += blockDim.y) {
                    const int b = s * t.nRg + k;
                    double source = 0.0;
                    for (int e = t.offsets[b]; e < t.offsets[b + 1]; ++e) {
                        const double factor_rate = Classes ? product[e] : t.decay[e] ? t.rate[e] : __dmul_rn(gas, t.rate[e]);
                        source = __dadd_rn(source, __dmul_rn(factor_rate, q(t.parent[e], t.parent_bin[e])));
                    }
                    const std::size_t index = Classes ? static_cast<std::size_t>(c) * bins + b : static_cast<std::size_t>(b) * cells + r;
                    if constexpr (Record) record(s, k) = source;
                    double &x = q(s, k);
                    x = divide(__dadd_rn(x, __dmul_rn(dt, source)), p.denominator[index], p.reciprocal[index]);
                }
                __syncthreads(); // inactive threads too: every thread reaches every barrier
            }
        }

        __device__ __forceinline__ std::size_t cell_offset(const StateView &v, int r) {
            const int i = r / v.nz, j = r - i * v.nz;
            return static_cast<std::size_t>(i + NG) * v.row + (j + NG);
        }

        // Block = blockDim.x adjacent cells x blockDim.y lanes, state read in place.
        __device__ __forceinline__ GlobalCell record_cell(const StateView &v, double *production, int r, bool active) {
            return {production ? production + (active ? cell_offset(v, r) : 0) : nullptr, v.species_stride, v.plane};
        }

        template <bool Classes, bool Record>
        __global__ void nuclear_global(StateView v, NuclearView t, NuclearPrecomputed p, int cells, double *production) {
            const int r = blockIdx.x * blockDim.x + threadIdx.x; // i*nz + j
            const bool active = r < cells;
            const GlobalCell q{v.q + (active ? cell_offset(v, r) : 0), v.species_stride, v.plane};
            react<Classes, Record>(q, t, p, r, cells, active, record_cell(v, production, r, active));
        }

        // Step 9: the block's cells (all species and bins) are copied to shared memory,
        // updated there, and written back once: each parent value is read ~ten times
        // per daughter species, which otherwise goes to global memory.
        template <bool Classes, bool Record>
        __global__ void nuclear_shared(StateView v, NuclearView t, NuclearPrecomputed p, int cells, double *production) {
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
            react<Classes, Record>(SharedCell{tile + threadIdx.x, t.nRg, C}, t, p, r, cells, active,
                                   record_cell(v, production, r, active));
            for (int idx = tid; idx < values; idx += threads) {
                const int c = idx % C, sk = idx / C;
                if (first + c < cells) v.q[static_cast<std::size_t>(sk) * v.plane + cell_offset(v, first + c)] = tile[idx];
            }
        }

        // C14: one step with the stored production, every (cell, bin) independent.
        template <bool Classes>
        __global__ void nuclear_frozen(StateView v, NuclearView t, NuclearPrecomputed p, int cells, const double *production) {
            const int r = blockIdx.x * blockDim.x + threadIdx.x;
            if (r >= cells) return;
            const int bins = t.count * t.nRg;
            const std::size_t offset = cell_offset(v, r);
            const int c = Classes ? p.gas_class[r] : 0;
            for (int b = blockIdx.y; b < bins; b += gridDim.y) {
                const int s = b / t.nRg, k = b - s * t.nRg;
                const std::size_t at = static_cast<std::size_t>(s) * v.species_stride + static_cast<std::size_t>(k) * v.plane + offset;
                const std::size_t index = Classes ? static_cast<std::size_t>(c) * bins + b : static_cast<std::size_t>(b) * cells + r;
                v.q[at] = divide(__dadd_rn(v.q[at], __dmul_rn(t.dt, production[at])), p.denominator[index], p.reciprocal[index]);
            }
        }

        template <bool Classes, bool Record>
        void launch(StateView state, const NuclearView &t, const NuclearPrecomputed &p, double *production, cudaStream_t stream) {
            const int cells = state.nR * state.nz;
            const int lanes = t.nRg < MAX_LANES ? t.nRg : MAX_LANES;
            // Most adjacent cells (16, 8, ..., 1) whose values fit in shared memory.
            const std::size_t per_cell = static_cast<std::size_t>(t.count) * t.nRg * sizeof(double);
            int C = 16;
            while (C > 1 && (C * per_cell > SHARED_LIMIT || C * lanes > MAX_THREADS)) C /= 2;
            if (C * per_cell <= SHARED_LIMIT) {
                nuclear_shared<Classes, Record><<<(cells + C - 1) / C, dim3(C, lanes), C * per_cell, stream>>>(state, t, p, cells, production);
            } else {
                // Too many species x bins for one cell in shared memory: read the state in place.
                nuclear_global<Classes, Record><<<(cells + 15) / 16, dim3(16, lanes), 0, stream>>>(state, t, p, cells, production);
            }
            CUDA_CHECK_KERNEL();
        }

        unsigned blocks_for(long long n) { return static_cast<unsigned>((n + 255) / 256); }

    } // namespace

    DeviceNuclear::DeviceNuclear(const cr_nuclear::Solver::Tables &t, int max_gas_classes) : tables_(t), view_(tables_.view()) {
        // The kernel updates the bins of a species in parallel, which needs every
        // transfer into species s to come from another species (true by construction).
        for (int s = 0; s < t.count; ++s)
            for (int e = t.offsets[static_cast<std::size_t>(s) * t.nRg]; e < t.offsets[static_cast<std::size_t>(s + 1) * t.nRg]; ++e)
                if (t.parent[e] == s) throw std::invalid_argument("Nuclear transfer from a species into itself");
        const int cells = t.nR * t.nz, bins = t.count * t.nRg, entries = static_cast<int>(t.rate.size());
        if (t.dt == 0.0 || cells == 0 || bins == 0) return; // apply() does nothing

        // Distinct gas values (by bit pattern, so -0.0 and +0.0 stay apart).
        std::map<std::uint64_t, int> distinct;
        std::vector<unsigned char> gas_class(cells);
        std::vector<double> class_gas;
        for (int r = 0; r < cells && static_cast<int>(class_gas.size()) <= max_gas_classes; ++r) {
            std::uint64_t bits;
            std::memcpy(&bits, &t.gas[r], sizeof bits);
            const auto [it, inserted] = distinct.emplace(bits, static_cast<int>(class_gas.size()));
            if (inserted) class_gas.push_back(t.gas[r]);
            gas_class[r] = static_cast<unsigned char>(it->second);
        }
        const bool classes = static_cast<int>(class_gas.size()) <= max_gas_classes && max_gas_classes <= 255;
        const int units = classes ? static_cast<int>(class_gas.size()) : cells;
        denominator_.allocate(static_cast<std::size_t>(bins) * units);
        reciprocal_.allocate(static_cast<std::size_t>(bins) * units);
        DeviceBuffer<double> unit_gas(classes ? class_gas : t.gas);
        denominators<<<blocks_for(static_cast<long long>(bins) * units), 256>>>(view_, unit_gas.data(), units, classes,
                                                                                  denominator_.data(), reciprocal_.data());
        CUDA_CHECK_KERNEL();
        if (classes) {
            gas_class_.assign(gas_class);
            product_.allocate(std::max<std::size_t>(1, static_cast<std::size_t>(units) * entries));
            if (entries > 0) {
                class_products<<<blocks_for(static_cast<long long>(units) * entries), 256>>>(view_, unit_gas.data(), units, entries,
                                                                                           product_.data());
                CUDA_CHECK_KERNEL();
            }
        }
        CUDA_CHECK(cudaDeviceSynchronize()); // unit_gas is freed on return
        pre_ = {denominator_.data(), reciprocal_.data(), classes ? gas_class_.data() : nullptr,
                classes ? product_.data() : nullptr, classes ? units : 0, entries};
    }

    namespace {
        void check_shape(const StateView &state, const NuclearView &t) {
            if (state.species != t.count || state.nR != t.nR || state.nz != t.nz || state.nrigidity != t.nRg)
                throw std::invalid_argument("Nuclear density must match the selected isotopes and grids");
        }
        bool idle(const StateView &state, const NuclearView &t) {
            return t.dt == 0.0 || state.nR * state.nz == 0 || t.count == 0 || t.nRg == 0;
        }
    } // namespace

    void DeviceNuclear::apply(StateView state, cudaStream_t stream) const {
        check_shape(state, view_);
        if (idle(state, view_)) return;
        if (pre_.classes > 0) launch<true, false>(state, view_, pre_, nullptr, stream);
        else launch<false, false>(state, view_, pre_, nullptr, stream);
    }

    void DeviceNuclear::prepare(StateView state) {
        check_shape(state, view_);
        const std::size_t n = static_cast<std::size_t>(state.species) * state.species_stride;
        if (production_.size() == n) return;
        production_.allocate(n);
        if (n > 0) CUDA_CHECK(cudaMemset(production_.data(), 0, n * sizeof(double)));
    }

    void DeviceNuclear::apply_recording(StateView state, cudaStream_t stream) const {
        check_shape(state, view_);
        if (production_.size() != static_cast<std::size_t>(state.species) * state.species_stride)
            throw std::logic_error("DeviceNuclear::apply_recording needs prepare()");
        if (idle(state, view_)) return;
        // The production array is the operator's scratch, written by a const call like the state.
        double *production = const_cast<double *>(production_.data());
        if (pre_.classes > 0) launch<true, true>(state, view_, pre_, production, stream);
        else launch<false, true>(state, view_, pre_, production, stream);
    }

    void DeviceNuclear::apply_frozen(StateView state, cudaStream_t stream) const {
        check_shape(state, view_);
        if (production_.size() != static_cast<std::size_t>(state.species) * state.species_stride)
            throw std::logic_error("DeviceNuclear::apply_frozen needs prepare()");
        if (idle(state, view_)) return;
        const int cells = state.nR * state.nz, bins = view_.count * view_.nRg;
        const dim3 grid((cells + 255) / 256, bins < 65535 ? bins : 65535);
        if (pre_.classes > 0) nuclear_frozen<true><<<grid, 256, 0, stream>>>(state, view_, pre_, cells, production_.data());
        else nuclear_frozen<false><<<grid, 256, 0, stream>>>(state, view_, pre_, cells, production_.data());
        CUDA_CHECK_KERNEL();
    }

} // namespace cr_cuda
