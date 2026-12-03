// GpuEvolver (CUDA_PORT.md steps 8-9, CUDA_PORT_CODEX.md C9, C13 and C14). See gpu_evolver.cuh.
#include "gpu_evolver.cuh"

#include "device_state.cuh"
#include "kernels_advection.cuh"
#include "kernels_diffusion.cuh"
#include "kernels_momentum.cuh"
#include "kernels_nuclear.cuh"
#include "kernels_pp.cuh"
#include "kernels_source.cuh"

#include <optional>
#include <stdexcept>

namespace cr_cuda {

    namespace {

        // Which solver an interval operator uses in a step.
        // Nuclear: Main (every step, interval 1), Record (new production stored) or Frozen.
        enum class Due { None, Main, Tail, Record, Frozen };

        struct StepKind {
            Due advection = Due::None, momentum = Due::None, nuclear = Due::None, pp = Due::None;
            bool tail() const {
                return advection == Due::Tail || momentum == Due::Tail || pp == Due::Tail;
            }
            // Graph slot of a step without tails.
            int index() const {
                return (advection == Due::Main) | (momentum == Due::Main) << 1 | (pp == Due::Main) << 2 |
                       (nuclear == Due::Record) << 3;
            }
        };

    } // namespace

    struct GpuEvolver::Impl {
        Impl(const std::vector<Field3D> &density, const Field3D &source_profile, const std::vector<double> &source_weights,
             double dt, double source_rate, const Schedule &s, const Operators &op)
            : schedule(s), proton(op.proton),
              state(static_cast<int>(density.size()), density.front()),
              source(source_profile, source_weights, dt, source_rate),
              diffusion(op.diffusion.tables()) {
            if (op.advection) {
                advection.emplace(op.advection->tables());
                if (op.advection_tail) advection_tail_dt = op.advection_tail->tables().dt;
            }
            if (op.momentum) momentum.emplace(op.momentum->tables());
            if (op.momentum && op.momentum_tail) momentum_tail.emplace(op.momentum_tail->tables());
            if (op.nuclear) nuclear.emplace(op.nuclear->tables());
            if (op.pp) pp.emplace(op.pp->tables());
            if (op.pp && op.pp_tail) pp_tail.emplace(op.pp_tail->tables());
            state.upload(density);
            // Scratch and flux arrays now, so that no step allocates (graph capture forbids it).
            const StateView v = state.view();
            diffusion.prepare(v);
            if (advection) advection->prepare(v);
            if (momentum) momentum->prepare(v);
            if (momentum_tail) momentum_tail->prepare(v);
            if (nuclear && schedule.nuclear_interval > 1) nuclear->prepare(v);
            CUDA_CHECK(cudaStreamCreate(&stream));
        }
        ~Impl() {
            for (cudaGraphExec_t &g : graphs)
                if (g) cudaGraphExecDestroy(g);
            if (stream) cudaStreamDestroy(stream);
        }
        Impl(const Impl &) = delete;
        Impl &operator=(const Impl &) = delete;

        // codex main.cpp's choice of solver for step n.
        StepKind kind(int n) const {
            const int steps = schedule.steps;
            const bool last = n + 1 == steps;
            StepKind k;
            if (advection)
                k.advection = (n + 1) % schedule.advection_interval == 0 ? Due::Main : last ? Due::Tail : Due::None;
            if (momentum)
                k.momentum = (n + 1) % schedule.momentum_interval == 0 ? Due::Main : last ? Due::Tail : Due::None;
            if (nuclear)
                k.nuclear = schedule.nuclear_interval == 1 ? Due::Main
                          : n % schedule.nuclear_interval == 0 ? Due::Record : Due::Frozen;
            if (pp)
                k.pp = (n + 1) % schedule.pp_interval == 0 ? Due::Main : last ? (pp_tail ? Due::Tail : Due::Main) : Due::None;
            return k;
        }

        void enqueue_source() { source.apply(state.view(), stream); }
        void enqueue_diffusion() { diffusion.apply(state.view(), stream); }
        void enqueue_advection(Due d) {
            if (d == Due::Main) advection->apply(state.view(), stream);
            else if (d == Due::Tail) advection->apply(state.view(), advection_tail_dt, stream);
        }
        void enqueue_momentum(Due d) {
            if (d == Due::Main) momentum->apply(state.view(), stream);
            else if (d == Due::Tail) momentum_tail->apply(state.view(), stream);
        }
        void enqueue_nuclear(Due d) {
            if (d == Due::Main) nuclear->apply(state.view(), stream);
            else if (d == Due::Record) nuclear->apply_recording(state.view(), stream);
            else if (d == Due::Frozen) nuclear->apply_frozen(state.view(), stream);
        }
        void enqueue_pp(Due d) {
            if (d == Due::Main) pp->apply(state.view(), proton, stream);
            else if (d == Due::Tail) pp_tail->apply(state.view(), proton, stream);
        }

        void enqueue_step(const StepKind &k) {
            enqueue_source();
            enqueue_diffusion();
            enqueue_advection(k.advection);
            enqueue_momentum(k.momentum);
            enqueue_nuclear(k.nuclear);
            enqueue_pp(k.pp);
        }

        // Instantiated graph of a step of kind k (no tails), captured on first use.
        cudaGraphExec_t graph(const StepKind &k) {
            cudaGraphExec_t &exec = graphs[k.index()];
            if (exec) return exec;
            cudaGraph_t captured = nullptr;
            CUDA_CHECK(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal));
            try {
                enqueue_step(k);
            } catch (...) {
                if (cudaStreamEndCapture(stream, &captured) == cudaSuccess && captured) cudaGraphDestroy(captured);
                throw;
            }
            CUDA_CHECK(cudaStreamEndCapture(stream, &captured));
            const cudaError_t error = cudaGraphInstantiate(&exec, captured, 0);
            cudaGraphDestroy(captured);
            if (error != cudaSuccess) {
                exec = nullptr;
                CUDA_CHECK(error);
            }
            return exec;
        }

        int remaining(int count) const {
            const int left = schedule.steps - done;
            if (count < 0) return left;
            if (count > left) throw std::out_of_range("GpuEvolver: run past the end of the schedule");
            return count;
        }

        Schedule schedule;
        int proton;
        int done = 0;
        double advection_tail_dt = 0.0;
        DeviceState state;
        DeviceSource source;
        DeviceDiffusion diffusion;
        std::optional<DeviceAdvection> advection;
        std::optional<DeviceMomentum> momentum, momentum_tail;
        std::optional<DeviceNuclear> nuclear;
        std::optional<DevicePp> pp, pp_tail;
        cudaStream_t stream = nullptr;
        cudaGraphExec_t graphs[16] = {};
#ifdef CR_CUDA_DEBUG
        bool use_graphs = false;
#else
        bool use_graphs = true;
#endif
    };

    GpuEvolver::GpuEvolver(const std::vector<Field3D> &density, const Field3D &source_profile,
                           const std::vector<double> &source_weights, double dt, double source_rate,
                           const Schedule &schedule, const Operators &operators) {
        if (density.empty()) throw std::invalid_argument("GpuEvolver needs at least one species");
        if (source_weights.size() != density.size())
            throw std::invalid_argument("GpuEvolver needs one source weight per species");
        if (schedule.steps < 0 || schedule.advection_interval < 1 || schedule.momentum_interval < 1 ||
            schedule.pp_interval < 1 || schedule.nuclear_interval < 1)
            throw std::invalid_argument("GpuEvolver needs steps >= 0 and intervals >= 1");
        const int steps = schedule.steps;
        if (operators.advection && steps % schedule.advection_interval != 0 && !operators.advection_tail)
            throw std::invalid_argument("GpuEvolver needs the advection tail solver for this step count");
        if (operators.momentum && steps % schedule.momentum_interval != 0 && !operators.momentum_tail)
            throw std::invalid_argument("GpuEvolver needs the momentum tail solver for this step count");
        if (operators.pp && (operators.proton < 0 || operators.proton >= static_cast<int>(density.size())))
            throw std::invalid_argument("GpuEvolver needs the proton species index for pp");
        impl_ = std::make_unique<Impl>(density, source_profile, source_weights, dt, source_rate, schedule, operators);
    }

    GpuEvolver::~GpuEvolver() = default;

    void GpuEvolver::use_graphs(bool on) noexcept {
#ifdef CR_CUDA_DEBUG
        (void)on;
#else
        impl_->use_graphs = on;
#endif
    }

    int GpuEvolver::step() const noexcept { return impl_->done; }

    void GpuEvolver::run(int count) {
        Impl &m = *impl_;
        const int n = m.remaining(count);
        for (int i = 0; i < n; ++i, ++m.done) {
            const StepKind k = m.kind(m.done);
            if (m.use_graphs && !k.tail())
                CUDA_CHECK(cudaGraphLaunch(m.graph(k), m.stream));
            else
                m.enqueue_step(k);
        }
        CUDA_CHECK(cudaStreamSynchronize(m.stream));
    }

    GpuEvolver::Profile GpuEvolver::profile(int count) {
        Impl &m = *impl_;
        const int n = m.remaining(count);
        cudaEvent_t e[7];
        for (cudaEvent_t &x : e) CUDA_CHECK(cudaEventCreate(&x));
        Profile p;
        try {
            for (int i = 0; i < n; ++i, ++m.done) {
                const StepKind k = m.kind(m.done);
                CUDA_CHECK(cudaEventRecord(e[0], m.stream));
                m.enqueue_source();
                CUDA_CHECK(cudaEventRecord(e[1], m.stream));
                m.enqueue_diffusion();
                CUDA_CHECK(cudaEventRecord(e[2], m.stream));
                m.enqueue_advection(k.advection);
                CUDA_CHECK(cudaEventRecord(e[3], m.stream));
                m.enqueue_momentum(k.momentum);
                CUDA_CHECK(cudaEventRecord(e[4], m.stream));
                m.enqueue_nuclear(k.nuclear);
                CUDA_CHECK(cudaEventRecord(e[5], m.stream));
                m.enqueue_pp(k.pp);
                CUDA_CHECK(cudaEventRecord(e[6], m.stream));
                CUDA_CHECK(cudaEventSynchronize(e[6]));
                float ms[6];
                for (int j = 0; j < 6; ++j) CUDA_CHECK(cudaEventElapsedTime(&ms[j], e[j], e[j + 1]));
                p.source += ms[0];
                p.diffusion += ms[1];
                p.advection += ms[2];
                p.momentum += ms[3];
                p.nuclear += ms[4];
                p.pp += ms[5];
                ++p.steps;
            }
        } catch (...) {
            for (cudaEvent_t &x : e) cudaEventDestroy(x);
            throw;
        }
        for (cudaEvent_t &x : e) CUDA_CHECK(cudaEventDestroy(x));
        return p;
    }

    void GpuEvolver::download(std::vector<Field3D> &density) const {
        CUDA_CHECK(cudaStreamSynchronize(impl_->stream));
        impl_->state.download(density);
    }

} // namespace cr_cuda
