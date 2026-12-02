// GpuEvolver (CUDA_PORT.md steps 8 and 9). See gpu_evolver.cuh.
#include "gpu_evolver.cuh"

#include "device_state.cuh"
#include "kernels_advection.cuh"
#include "kernels_diffusion.cuh"
#include "kernels_momentum.cuh"
#include "kernels_nuclear.cuh"
#include "kernels_source.cuh"

#include <optional>
#include <stdexcept>

namespace cr_cuda {

    namespace {

        // What one step of main.cpp's loop does about advection.
        enum StepKind { NoAdvection = 0, Advection = 1, FinalAdvection = 2 };

    } // namespace

    struct GpuEvolver::Impl {
        Impl(const std::vector<Field3D> &density, const Field3D &source_profile, const std::vector<double> &source_weights,
             double dt_, double source_rate, int interval, const Operators &op)
            : dt(dt_), advection_interval(interval),
              state(static_cast<int>(density.size()), density.front()),
              source(source_profile, source_weights, dt_, source_rate),
              diffusion(op.diffusion.tables()) {
            if (op.advection) advection.emplace(op.advection->tables());
            if (op.momentum) momentum.emplace(op.momentum->tables());
            if (op.nuclear) nuclear.emplace(op.nuclear->tables());
            state.upload(density);
            // Scratch and flux arrays now, so that no step allocates (graph capture forbids it).
            diffusion.prepare(state.view());
            if (advection) advection->prepare(state.view());
            CUDA_CHECK(cudaStreamCreate(&stream));
        }
        ~Impl() {
            for (cudaGraphExec_t &g : graphs)
                if (g) cudaGraphExecDestroy(g);
            if (stream) cudaStreamDestroy(stream);
        }
        Impl(const Impl &) = delete;
        Impl &operator=(const Impl &) = delete;

        StepKind kind(int step, int steps) const {
            if (!advection) return NoAdvection;
            if ((step + 1) % advection_interval == 0) return Advection;
            return step + 1 == steps ? FinalAdvection : NoAdvection;
        }

        void enqueue_source() { source.apply(state.view(), stream); }
        void enqueue_diffusion() { diffusion.apply(state.view(), stream); }
        void enqueue_advection(StepKind k, int steps) {
            if (k == Advection) advection->apply(state.view(), stream);
            else if (k == FinalAdvection) advection->apply(state.view(), (steps % advection_interval) * dt, stream); // main.cpp's final_advection dt
        }
        void enqueue_momentum() { if (momentum) momentum->apply(state.view(), stream); }
        void enqueue_nuclear() { if (nuclear) nuclear->apply(state.view(), stream); }

        void enqueue_step(StepKind k, int steps) {
            enqueue_source();
            enqueue_diffusion();
            enqueue_advection(k, steps);
            enqueue_momentum();
            enqueue_nuclear();
        }

        // Instantiated graph of one step of kind k (NoAdvection or Advection), captured on first use.
        cudaGraphExec_t graph(StepKind k) {
            cudaGraphExec_t &exec = graphs[k];
            if (exec) return exec;
            cudaGraph_t captured = nullptr;
            CUDA_CHECK(cudaStreamBeginCapture(stream, cudaStreamCaptureModeThreadLocal));
            try {
                enqueue_step(k, 0); // steps only matters for FinalAdvection, never captured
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

        double dt;
        int advection_interval;
        DeviceState state;
        DeviceSource source;
        DeviceDiffusion diffusion;
        std::optional<DeviceAdvection> advection;
        std::optional<DeviceMomentum> momentum;
        std::optional<DeviceNuclear> nuclear;
        cudaStream_t stream = nullptr;
        cudaGraphExec_t graphs[2] = {nullptr, nullptr};
#ifdef CR_CUDA_DEBUG
        bool use_graphs = false;
#else
        bool use_graphs = true;
#endif
    };

    GpuEvolver::GpuEvolver(const std::vector<Field3D> &density, const Field3D &source_profile,
                           const std::vector<double> &source_weights, double dt, double source_rate,
                           int advection_interval, const Operators &operators) {
        if (density.empty()) throw std::invalid_argument("GpuEvolver needs at least one species");
        if (source_weights.size() != density.size())
            throw std::invalid_argument("GpuEvolver needs one source weight per species");
        if (advection_interval < 1) throw std::invalid_argument("advection_interval must be at least 1");
        impl_ = std::make_unique<Impl>(density, source_profile, source_weights, dt, source_rate, advection_interval, operators);
    }

    GpuEvolver::~GpuEvolver() = default;

    void GpuEvolver::use_graphs(bool on) noexcept {
#ifdef CR_CUDA_DEBUG
        (void)on;
#else
        impl_->use_graphs = on;
#endif
    }

    void GpuEvolver::run(int steps) {
        Impl &m = *impl_;
        for (int n = 0; n < steps; ++n) {
            const StepKind k = m.kind(n, steps);
            if (m.use_graphs && k != FinalAdvection)
                CUDA_CHECK(cudaGraphLaunch(m.graph(k), m.stream));
            else
                m.enqueue_step(k, steps);
        }
        CUDA_CHECK(cudaStreamSynchronize(m.stream));
    }

    GpuEvolver::Profile GpuEvolver::profile(int steps) {
        Impl &m = *impl_;
        cudaEvent_t e[6];
        for (cudaEvent_t &x : e) CUDA_CHECK(cudaEventCreate(&x));
        Profile p;
        try {
            for (int n = 0; n < steps; ++n) {
                const StepKind k = m.kind(n, steps);
                CUDA_CHECK(cudaEventRecord(e[0], m.stream));
                m.enqueue_source();
                CUDA_CHECK(cudaEventRecord(e[1], m.stream));
                m.enqueue_diffusion();
                CUDA_CHECK(cudaEventRecord(e[2], m.stream));
                m.enqueue_advection(k, steps);
                CUDA_CHECK(cudaEventRecord(e[3], m.stream));
                m.enqueue_momentum();
                CUDA_CHECK(cudaEventRecord(e[4], m.stream));
                m.enqueue_nuclear();
                CUDA_CHECK(cudaEventRecord(e[5], m.stream));
                CUDA_CHECK(cudaEventSynchronize(e[5]));
                float ms[5];
                for (int i = 0; i < 5; ++i) CUDA_CHECK(cudaEventElapsedTime(&ms[i], e[i], e[i + 1]));
                p.source += ms[0];
                p.diffusion += ms[1];
                p.advection += ms[2];
                p.momentum += ms[3];
                p.nuclear += ms[4];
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
