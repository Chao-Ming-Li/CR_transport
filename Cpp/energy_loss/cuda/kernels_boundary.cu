// Ghost-cell fill kernels. See kernels_boundary.cuh.
#include "kernels_boundary.cuh"

namespace cr_cuda {

    namespace {

        constexpr int NG = DeviceState::NG;
        constexpr int THREADS = 128;

        unsigned blocks_for(std::size_t n) { return static_cast<unsigned>((n + THREADS - 1) / THREADS); }

        __global__ void vertical_ghosts(StateView v, std::size_t rows) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= rows) return;
            const std::size_t sk = n / v.nR;
            const int i = static_cast<int>(n - sk * v.nR);
            const int s = static_cast<int>(sk / v.nrigidity);
            const int k = static_cast<int>(sk - static_cast<std::size_t>(s) * v.nrigidity);
            double *row = v.q + s * v.species_stride + k * v.plane + static_cast<std::size_t>(i + NG) * v.row + NG;
            row[v.nz] = 0.0;
            row[v.nz + 1] = 0.0;
            row[-1] = row[0];
            row[-2] = row[1];
        }

        __global__ void radial_ghosts(StateView v, std::size_t columns) {
            const std::size_t n = blockIdx.x * static_cast<std::size_t>(blockDim.x) + threadIdx.x;
            if (n >= columns) return;
            const std::size_t sk = n / v.row;
            const int col = static_cast<int>(n - sk * v.row); // j + NG
            const int s = static_cast<int>(sk / v.nrigidity);
            const int k = static_cast<int>(sk - static_cast<std::size_t>(s) * v.nrigidity);
            double *p = v.q + s * v.species_stride + k * v.plane + col; // p[(i + NG) * row]
            const std::size_t row = v.row;
            p[(v.nR + NG) * row] = 0.0;
            p[(v.nR + NG + 1) * row] = 0.0;
            p[(NG - 1) * row] = p[NG * row];
            p[(NG - 2) * row] = p[(NG + 1) * row];
        }

    } // namespace

    void launch_vertical_ghosts(StateView state, cudaStream_t stream) {
        const std::size_t rows = static_cast<std::size_t>(state.species) * state.nrigidity * state.nR;
        if (rows == 0) return;
        vertical_ghosts<<<blocks_for(rows), THREADS, 0, stream>>>(state, rows);
        CUDA_CHECK_KERNEL();
    }

    void launch_radial_ghosts(StateView state, cudaStream_t stream) {
        const std::size_t columns = static_cast<std::size_t>(state.species) * state.nrigidity * state.row;
        if (columns == 0) return;
        radial_ghosts<<<blocks_for(columns), THREADS, 0, stream>>>(state, columns);
        CUDA_CHECK_KERNEL();
    }

    void launch_boundary_conditions(StateView state, cudaStream_t stream) {
        launch_vertical_ghosts(state, stream);
        launch_radial_ghosts(state, stream);
    }

} // namespace cr_cuda
